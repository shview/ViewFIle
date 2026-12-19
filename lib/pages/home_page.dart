import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../api/engine_api.dart';
import '../utils/archive_support.dart';
import '../utils/format.dart';
import '../utils/index_bootstrap.dart';
import '../utils/watcher_lifecycle.dart';
import 'app_data_page.dart';
import 'apps_page.dart';
import 'apk_page.dart';
import 'batch_rename_page.dart';
import 'bookmarks_page.dart';
import 'dupe_page.dart';
import 'image_viewer_page.dart';
import 'media_viewer_page.dart';
import 'search_page.dart';
import 'settings_page.dart';
import 'dest_picker_page.dart';
import 'storage_analysis_page.dart';
import 'text_preview_page.dart';
import 'tips_page.dart';

const kSdcard = '/storage/emulated/0';

const _imageExts = {
  'jpg',
  'jpeg',
  'png',
  'gif',
  'webp',
  'heic',
  'heif',
  'bmp',
  'dng',
  'avif',
};

bool isImageName(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 && _imageExts.contains(name.substring(dot + 1).toLowerCase());
}

const _videoExts = {
  'mp4',
  'mkv',
  'avi',
  'mov',
  'webm',
  '3gp',
  'm4v',
  'flv',
  'ts',
  'mpeg',
  'mpg',
};

const _audioExts = {
  'mp3',
  'flac',
  'wav',
  'ogg',
  'm4a',
  'aac',
  'opus',
  'amr',
  'wma',
  'mid',
};

bool isVideoName(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 && _videoExts.contains(name.substring(dot + 1).toLowerCase());
}

bool isAudioName(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 && _audioExts.contains(name.substring(dot + 1).toLowerCase());
}

const _textExts = {
  'txt',
  'log',
  'md',
  'json',
  'xml',
  'csv',
  'html',
  'htm',
  'js',
  'ts',
  'mjs',
  'css',
  'scss',
  'yml',
  'yaml',
  'ini',
  'conf',
  'cfg',
  'properties',
  'prop',
  'toml',
  'gradle',
  'sh',
  'bat',
  'ps1',
  'py',
  'rb',
  'java',
  'kt',
  'kts',
  'c',
  'h',
  'cpp',
  'hpp',
  'cs',
  'go',
  'rs',
  'swift',
  'php',
  'sql',
  'svg',
  'gitignore',
  'gitattributes',
  'editorconfig',
  'env',
};

bool isTextLikeName(String name) {
  final dot = name.lastIndexOf('.');
  final ext = dot > 0 ? name.substring(dot + 1).toLowerCase() : '';
  if (ext.isEmpty) return false;
  if (_textExts.contains(ext)) return true;
  // .gitignore / .env 这类“扩展名即全名”的文件
  return _textExts.contains(name.toLowerCase());
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  final _api = EngineApi();
  final _searchCtl = TextEditingController();
  Timer? _debounce;

  bool? _hasPerm; // null = 检查中
  bool _root = false;
  bool _scanning = false;
  String _statusLine = '';
  int _entries = 0;
  bool _rootIndex = true;
  bool _systemIndex = false;
  bool _deepData = false;

  // 浏览状态
  String _currentDir = kSdcard;
  List<Map<dynamic, dynamic>> _dirEntries = const [];
  bool _loadingDir = false;
  String? _dirError;

  // 搜索状态（主页搜索已迁移至搜索专页，此处仅保留浏览所需）
  List<Map<dynamic, dynamic>> _results = const [];
  final int _scopeMode = 0;
  List<Map<dynamic, dynamic>> _viewBase = const [];
  String? _category;

  // 懒加载搜索会话（普通搜索走引擎会话：总数即时、内容按需取）
  int _sessId = -1;
  int _sessTotal = 0;
  static const _pageSize = 300;
  final _pages = <int, List<Map<dynamic, dynamic>>>{};

  // 搜索历史
  final _searchFocus = FocusNode();

  // 排序：name | size | time
  String _sortKey = 'name';
  bool _sortDesc = false;

  /// 传给引擎的排序键：浏览页只有 name/size/time。搜索页可能把 `relevance`
  /// 写进同一个偏好键（`sortKey`），这里不认识的值一律按名称排序，
  /// 免得浏览结果的顺序变成相关度序。
  String get _engineSortKey =>
      _sortKey == 'size' || _sortKey == 'time' ? _sortKey : 'name';
  bool _showHidden = false;
  bool _compactDb = false;
  String _tier = 'NONE'; // ROOT | SHIZUKU | NONE
  int _lastScanMs = 0;
  int _loadMs = 0;
  int _unreadableDirs = 0; // 最近一次全量扫描里列不出内容的目录数
  bool _watcherDesiredForeground = true;

  // 按应用检索：{pkg, label, dirs}
  Map<String, dynamic>? _appScope;

  // 多选状态（浏览/搜索共用）
  bool _selecting = false;
  final Set<String> _selected = {};
  String? _anchorPath; // 区间选择锚点（上次点选的项）
  StreamSubscription<Map<dynamic, dynamic>>? _scanEventsSubscription;
  int _publishedRevision = -1;
  int _dirLoadSeq = 0;

  bool get _isSearching =>
      _searchCtl.text.trim().isNotEmpty || _appScope != null;
  List<Map<dynamic, dynamic>> get _displayList =>
      _isSearching ? _results : _dirEntries;

  /// 普通（引擎）搜索 = 懒加载会话；“当前界面”/应用检索默认视图走本地列表
  bool get _isLazySession =>
      _isSearching && _appScope == null && _scopeMode != 2 && _sessId >= 0;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scanEventsSubscription = _api.scanEvents().listen(
      _onScanEvent,
      onError: (_) {},
    );
    _prefsReady = _loadPrefs();
    _bootstrap();
  }

  Future<void>? _prefsReady;

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _rootIndex = prefs.getBool('rootIndex') ?? true;
      _systemIndex = prefs.getBool('systemIndex') ?? false;
      _deepData = prefs.getBool('deepDataIndex') ?? false;
      _sortKey = prefs.getString('sortKey') ?? 'name';
      _sortDesc = prefs.getBool('sortDesc') ?? false;
      _showHidden = prefs.getBool('showHidden') ?? false;
      _compactDb = prefs.getBool('compactDb') ?? false;
    });
    if (_rootIndex) {
      final r = await _api.hasRoot();
      if (mounted) setState(() => _root = r);
    }
  }

  Future<void> _saveSort() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('sortKey', _sortKey);
    await p.setBool('sortDesc', _sortDesc);
  }

  Future<void> _bootstrap() async {
    await _prefsReady; // 必须先拿到真实配置，否则深度开关等会被漏检（走同步收敛的错路）
    final ok = await _api.hasPermission();
    if (!mounted) return;
    setState(() => _hasPerm = ok);
    if (!ok) return;
    final n = await _api.ensureIndexLoaded(); // 先载入索引（目录统计依赖它）
    final loadDisposition = classifyIndexLoad(n);
    if (loadDisposition == IndexLoadDisposition.rebuildCompact) {
      // 原生已清掉超预算/损坏的库；持久关闭深度索引后只尝试一次精简重建，
      // 避免下次启动继续用原配置重建并再次触发同一保护。
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('deepDataIndex', false);
      if (!mounted) return;
      setState(() {
        _deepData = false;
        _entries = 0;
        _statusLine = '索引无法载入或超出内存预算，正在以精简模式重建…';
      });
      _loadDir(_currentDir);
      await _api.startScan(
        rootIndex: _rootIndex,
        systemIndex: _systemIndex,
        deepData: false,
        compactDb: _compactDb,
      );
      _ensureWatcher();
      return;
    }
    if (!mounted) return;
    setState(() => _entries = n);
    _loadDir(_currentDir);
    if (await _api.needsRescan(
      rootIndex: _rootIndex,
      systemIndex: _systemIndex,
      deepData: _deepData,
    )) {
      // 配置指纹识别首次构建和配置变更，也允许已发布的空索引。
      await _api.startScan(
        rootIndex: _rootIndex,
        systemIndex: _systemIndex,
        deepData: _deepData,
        compactDb: _compactDb,
      );
    } else {
      _ensureWatcher();
      _reconcileForeground();
      _refreshStats();
      unawaited(_autoSync());
      return;
    }
    _ensureWatcher();
  }

  /// 打开 app 时的静默增量对账
  Future<void> _autoSync() async {
    final r = await _api.startSync(rootIndex: _rootIndex, deepData: _deepData);
    if (!mounted || r['ok'] != true) return;
    final a = (r['added'] as num?)?.toInt() ?? 0;
    final rm = (r['removed'] as num?)?.toInt() ?? 0;
    final up = (r['updated'] as num?)?.toInt() ?? 0;
    final ms = (r['elapsedMs'] as num?)?.toInt() ?? 0;
    debugPrint('[ViewFile] 增量同步: +$a -$rm ~$up, ${ms}ms');
  }

  Future<void> _refreshStats() async {
    final revision = _publishedRevision;
    final s = await _api.stats();
    if (!mounted) return;
    setState(() {
      if (revision == _publishedRevision) {
        _entries = (s['entries'] as num?)?.toInt() ?? _entries;
      }
      _lastScanMs = (s['lastScanMs'] as num?)?.toInt() ?? _lastScanMs;
      _loadMs = (s['loadMs'] as num?)?.toInt() ?? _loadMs;
      _root = s['root'] == true;
      _tier = (s['tier'] as String?) ?? 'NONE';
      _unreadableDirs = (s['unreadableDirs'] as num?)?.toInt() ?? 0;
    });
  }

  // ---------- 扫描事件 ----------

  void _onScanEvent(Map<dynamic, dynamic> e) {
    if (!mounted) return;
    final type = e['type'] as String?;
    if (type == 'progress') {
      final files = e['files'] as int? ?? 0;
      final dirs = e['dirs'] as int? ?? 0;
      final sec = ((e['elapsedMs'] as num?)?.toDouble() ?? 0) / 1000.0;
      setState(() {
        _scanning = true;
        _statusLine = '索引中：$files 文件 · $dirs 文件夹 · ${sec.toStringAsFixed(1)}s';
      });
    } else if (type == 'done') {
      setState(() {
        _scanning = false;
        _entries = (e['files'] as int? ?? 0) + (e['dirs'] as int? ?? 0);
        _statusLine = '';
      });
      _refreshStats();
      _ensureWatcher();
    } else if (type == 'indexPublished') {
      final revision = (e['revision'] as num?)?.toInt();
      if (revision == null || revision <= _publishedRevision) return;
      setState(() {
        _publishedRevision = revision;
        _entries = (e['entries'] as num?)?.toInt() ?? _entries;
      });
      _rerun();
    } else if (type == 'error') {
      setState(() {
        _scanning = false;
        final retained = e['oldIndexRetained'] == true;
        final deep = e['deepRequested'] == true
            ? '；深度索引未生效，${retained ? '仍保留旧索引' : '旧索引状态需复核'}'
            : '；新索引未发布，${retained ? '仍保留旧索引' : '旧索引状态需复核'}';
        _statusLine = '扫描失败: ${e['error']}$deep';
      });
    }
  }

  // 去重由引擎侧健康检查负责（避免空库期误启后无法替换）
  void _ensureWatcher() {
    if (_hasPerm != true || !_watcherDesiredForeground) return;
    _api.startWatcher(
      rootIndex: _rootIndex,
      deepData: _deepData,
      lifecycleIntent: watcherLifecycleIntents.next(),
    );
  }

  void _reconcileForeground() {
    if (_hasPerm != true || !_watcherDesiredForeground) return;
    final current = _currentDir;
    final directories = {
      if (current != '/' && !VFArchives.isVirtual(current)) current,
      '$kSdcard/Download',
      '$kSdcard/DCIM',
    };
    _hintDirectories(directories);
  }

  void _hintDirectories(Set<String> directories) {
    unawaited(
      _api.hintChangedDirectories(directories).catchError((Object e) {
        debugPrint('[ViewFile] 前台对账请求失败: $e');
      }),
    );
  }

  void _maybeStopWatcher() {
    _api.stopWatcher(lifecycleIntent: watcherLifecycleIntents.next());
  }

  // ---------- 浏览 ----------

  Future<void> _loadDir(String path, {bool seamless = false}) async {
    final request = ++_dirLoadSeq;
    if (_hasPerm == true &&
        _watcherDesiredForeground &&
        !seamless &&
        path != '/' &&
        path != _currentDir &&
        !VFArchives.isVirtual(path)) {
      _hintDirectories({path});
    }
    // 无缝模式（增量同步触发）：同路径重载时保留旧列表显示，不闪加载圈、不清多选
    final keepDisplay =
        seamless && path == _currentDir && _dirEntries.isNotEmpty;
    setState(() {
      _currentDir = path;
      if (!keepDisplay) _loadingDir = true;
      _dirError = null;
      if (!seamless) _exitSelectionRaw();
    });
    // 压缩包虚拟路径：Dart 侧列目录
    if (VFArchives.isVirtual(path)) {
      final (zipPath, inner) = VFArchives.splitVirtual(path);
      final entries = await VFArchives.listDir(zipPath, inner);
      if (!mounted || request != _dirLoadSeq) return;
      setState(() {
        _loadingDir = false;
        _dirEntries = entries;
        _viewBase = entries;
        if (entries.isEmpty && !keepDisplay) {
          _dirError = '无法读取压缩包（损坏、加密或不支持）';
        }
      });
      return;
    }
    final r = await _api.listDir(path);
    if (!mounted || request != _dirLoadSeq) return;
    setState(() {
      _loadingDir = false;
      if (r['ok'] == true) {
        _dirEntries = List<Map<dynamic, dynamic>>.from(
          r['entries'] ?? const [],
        );
        _viewBase = _dirEntries;
      } else {
        _dirEntries = const [];
        _dirError = r['error'] as String?;
      }
    });
  }

  void _navigateUp() {
    if (VFArchives.isVirtual(_currentDir)) {
      final (zipPath, inner) = VFArchives.splitVirtual(_currentDir);
      if (inner.contains('/')) {
        _loadDir('$zipPath!/${inner.substring(0, inner.lastIndexOf('/'))}');
      } else {
        // 已在 zip 根：回到压缩包所在目录
        final parent = zipPath.substringBeforeLast('/');
        _loadDir(parent.isEmpty ? '/' : parent);
      }
      return;
    }
    if (_currentDir == kSdcard && !_root) return;
    if (_currentDir == '/') return;
    final parent = _currentDir.substringBeforeLast('/');
    _loadDir(parent.isEmpty ? '/' : parent);
  }

  /// 点击顶栏/路径条输入路径直接跳转
  Future<void> _showPathInput() async {
    if (_isSearching || _appScope != null) return;
    final ctl = TextEditingController(text: _currentDir);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('转到路径'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '如 /storage/emulated/0/Download',
            border: OutlineInputBorder(),
            isDense: true,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('转到'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final p = ctl.text.trim();
    if (p.isEmpty) return;
    _searchCtl.clear();
    setState(() {
      _appScope = null;
      _results = const [];
    });
    _loadDir(p);
  }

  // ---------- 搜索 ----------

  int _querySeq = 0; // 搜索请求序号：防响应乱序（旧查询后到覆盖新结果）
  bool _sessionRebuilding = false; // 会话失效重建退避

  Future<void> _runQuery(String q, {bool seamless = false}) async {
    if (!mounted) return;
    final seq = ++_querySeq;
    _queryInFlight = false;
    // 应用检索默认视图：显示该应用的几个根目录入口（可点进去浏览）
    if (_appScope != null && q.trim().isEmpty) {
      final dirs = List<String>.from(_appScope!['dirs']);
      setState(() {
        _results = dirs
            .map(
              (d) => <dynamic, dynamic>{
                'path': d,
                'name': _appDirLabel(d),
                'isDir': true,
                'size': 0,
                'mtime': 0,
              },
            )
            .toList();
        _viewBase = _results;
        _sessId = -1;
        _sessTotal = 0;
        _pages.clear();
        _stalePages.clear();
      });
      return;
    }
    if (_appScope == null && q.trim().isEmpty) {
      setState(() {
        _results = const [];
        _sessId = -1;
        _sessTotal = 0;
        _pages.clear();
        _stalePages.clear();
      });
      return;
    }
    final localFilter =
        _appScope == null &&
        // “当前界面” 或 压缩包虚拟层级内（引擎目录表无虚拟路径，
        // 需要在本地列表内过滤）
        (_scopeMode == 2 ||
            (_scopeMode == 0 && VFArchives.isVirtual(_currentDir)));
    if (localFilter) {
      final needle = q.trim().toLowerCase();
      setState(() {
        _results =
            _viewBase
                .where(
                  (e) => ((e['name'] as String?) ?? '').toLowerCase().contains(
                    needle,
                  ),
                )
                .where(
                  (e) => _category == null || _matchCategory(e, _category!),
                )
                .where(
                  (e) =>
                      _showHidden ||
                      !((e['name'] as String? ?? '').startsWith('.')),
                )
                .toList()
              ..sort(_clientSort);
        _sessId = -1;
        _sessTotal = 0;
        _pages.clear();
        _stalePages.clear();
      });
      return;
    }
    // 普通搜索：引擎懒加载会话（总数即时，内容按页取）
    List<String>? scopes;
    if (_appScope != null) {
      scopes = List<String>.from(_appScope!['dirs']);
    } else if (_scopeMode == 0) {
      scopes = [_currentDir];
    }
    _queryInFlight = true;
    try {
      final r = await _api.searchStart(
        q,
        scopes: scopes,
        sortKey: _engineSortKey,
        sortDesc: _sortDesc,
        category: _category,
        hideDot: !_showHidden,
      );
      if (!mounted || seq != _querySeq) return;
      final total = (r['total'] as num?)?.toInt() ?? 0;
      setState(() {
        _sessId = (r['id'] as num?)?.toInt() ?? -1;
        _sessTotal = total;
        _results = const [];
        _stalePages.clear();
        if (seamless && total > 0) {
          // 只请求可见的旧页；新页到达后覆盖这些占位结果。
          _pages.removeWhere((page, _) => page * _pageSize >= total);
          _stalePages.addAll(_pages.keys);
        } else {
          _pages.clear();
        }
      });
    } catch (error) {
      debugPrint('[ViewFile] 搜索失败: $error');
    } finally {
      if (seq == _querySeq) _queryInFlight = false;
    }
  }

  bool _queryInFlight = false;
  final _stalePages = <int>{};
  final _pendingPages = <(int, int)>{};

  /// 本地列表排序（“当前界面”/zip 内过滤结果用）
  int _clientSort(Map<dynamic, dynamic> a, Map<dynamic, dynamic> b) {
    int sizeOf(Map<dynamic, dynamic> e) => e['isDir'] == true
        ? ((e['dirSize'] as num?)?.toInt() ?? 0)
        : ((e['size'] as num?)?.toInt() ?? 0);
    int c;
    switch (_sortKey) {
      case 'size':
        c = sizeOf(a).compareTo(sizeOf(b));
      case 'time':
        c = ((a['mtime'] as num?)?.toInt() ?? 0).compareTo(
          (b['mtime'] as num?)?.toInt() ?? 0,
        );
      default:
        c = ((a['name'] as String? ?? '').toLowerCase()).compareTo(
          (b['name'] as String? ?? '').toLowerCase(),
        );
    }
    return _sortDesc ? -c : c;
  }

  static bool _matchCategory(Map<dynamic, dynamic> e, String cat) {
    final name = (e['name'] as String?) ?? '';
    bool extIn(Set<String> set) {
      final dot = name.lastIndexOf('.');
      return dot > 0 && set.contains(name.substring(dot + 1).toLowerCase());
    }

    switch (cat) {
      case 'image':
        return extIn(_imageExts);
      case 'video':
        return extIn(_videoExts);
      case 'audio':
        return extIn(_audioExts);
      case 'apk':
        return extIn({'apk', 'xapk', 'apks'});
      case 'archive':
        return extIn({'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'});
      case 'doc':
        return extIn({
          'pdf',
          'doc',
          'docx',
          'xls',
          'xlsx',
          'ppt',
          'pptx',
          'txt',
          'md',
          'epub',
          'mobi',
          'csv',
          'json',
          'xml',
          'html',
          'htm',
        });
      default:
        return true;
    }
  }

  /// 懒加载：取一页（300 条），带并发保护
  Future<void> _fetchPage(int page) async {
    final id = _sessId;
    final request = (id, page);
    if (id < 0 || !_pendingPages.add(request)) return;
    try {
      final rows = await _api.searchPage(id, page * _pageSize, _pageSize);
      if (!mounted || _sessId != id) return;
      if (rows.isEmpty && page * _pageSize < _sessTotal) {
        if (_sessionRebuilding || _queryInFlight) return;
        _sessionRebuilding = true;
        try {
          await _runQuery(_searchCtl.text, seamless: true);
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

  /// 懒加载行（未加载返回 null）
  Map<dynamic, dynamic>? _lazyRowAt(int i) {
    if (i >= _sessTotal) return null;
    final page = i ~/ _pageSize;
    final rows = _pages[page];
    if (rows == null || _stalePages.contains(page)) _fetchPage(page);
    if (rows == null) return null;
    final idx = i - page * _pageSize;
    return idx < rows.length && rows.isNotEmpty ? rows[idx] : null;
  }

  /// 当前已加载的可见行（懒加载模式：按会话顺序拼接各页）
  List<Map<dynamic, dynamic>> _loadedView() {
    if (!_isLazySession) return _sortedView();
    final out = <Map<dynamic, dynamic>>[];
    for (var i = 0; i < _sessTotal; i++) {
      final row = _lazyRowAt(i);
      if (row == null) break;
      out.add(row);
    }
    return out;
  }

  static String _appDirLabel(String dir) {
    if (dir.contains('/Android/data/')) return 'Android/data';
    if (dir.contains('/Android/obb/')) return 'Android/obb';
    if (dir.startsWith('/data/data/')) return 'data/data（应用私有）';
    return dir.substringAfterLast('/');
  }

  void _clearAppScope() {
    setState(() => _appScope = null);
    _runQuery(_searchCtl.text);
  }

  String get _scopeLabel => switch (_scopeMode) {
    1 => '全盘',
    2 => '当前界面',
    _ => '当前目录',
  };

  /// 操作完成后刷新当前视图（seamless：文件操作后的自动刷新也不闪屏）
  void _rerun({bool seamless = true}) {
    if (_isSearching) {
      if (_appScope == null &&
          _scopeMode == 2 &&
          !VFArchives.isVirtual(_currentDir)) {
        final path = _currentDir;
        unawaited(
          _loadDir(path, seamless: seamless).then((_) {
            if (mounted && path == _currentDir && _isSearching) {
              return _runQuery(_searchCtl.text, seamless: seamless);
            }
          }),
        );
      } else {
        _runQuery(_searchCtl.text, seamless: seamless);
      }
    } else {
      _loadDir(_currentDir, seamless: seamless);
    }
    _refreshStats();
  }

  // ---------- 多选 ----------

  void _enterSelection(String path) => setState(() {
    _selecting = true;
    _selected.add(path);
    _anchorPath = path;
  });

  void _toggle(String path) => setState(() {
    if (!_selected.remove(path)) {
      _selected.add(path);
    }
    _anchorPath = path; // 点选也更新锚点，供后续长按区间选
  });

  /// 长按已处于多选时：选中锚点到当前项之间的所有项（已加载范围内）
  void _rangeSelectTo(String path) {
    final paths = _loadedView().map((e) => e['path'] as String).toList();
    final a = paths.indexOf(_anchorPath ?? path);
    final b = paths.indexOf(path);
    if (a < 0 || b < 0) return;
    final lo = a < b ? a : b, hi = a < b ? b : a;
    setState(() => _selected.addAll(paths.sublist(lo, hi + 1)));
  }

  void _exitSelection() => setState(() => _exitSelectionRaw());

  void _exitSelectionRaw() {
    _selecting = false;
    _selected.clear();
    _anchorPath = null;
  }

  void _selectAll() {
    if (_isLazySession && _sessTotal > 2000) {
      // 大结果集：从引擎取全量路径（纯字符串，比整页数据轻得多）
      final id = _sessId;
      _api.searchPaths(id).then((paths) {
        if (!mounted || _sessId != id) return;
        setState(() => _selected.addAll(paths));
      });
      return;
    }
    setState(() {
      _selected.addAll(_loadedView().map((e) => e['path'] as String));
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

  bool get _allSelectedAreFiles =>
      _selectedItems.isNotEmpty &&
      _selectedItems.every((e) => e['isDir'] != true);

  static const _virtualNotice = '压缩包内的条目不能单独删除、复制、移动或改名';

  void _notify(String message) => ScaffoldMessenger.of(context)
      .showSnackBar(SnackBar(content: Text(message)));

  /// 压缩包内条目（虚拟路径）不能单独复制/移动/删除/改名：引擎改不了压缩包
  /// 内部，删除甚至会“报成功”。批量操作前先剔除，返回 (可操作条目, 剔除数)
  static (List<Map<dynamic, dynamic>>, int) _withoutVirtual(
      List<Map<dynamic, dynamic>> items) {
    final real = <Map<dynamic, dynamic>>[
      for (final e in items)
        if (!VFArchives.isVirtual(e['path'] as String? ?? '')) e,
    ];
    return (real, items.length - real.length);
  }

  // ---------- 文件操作 ----------

  Future<void> _openItem(Map<dynamic, dynamic> e) async {
    final path = e['path'] as String;
    List<String> toOpen = [path];
    if (VFArchives.isVirtual(path)) {
      final extracted = await VFArchives.extractFile(path);
      if (extracted == null) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('无法从压缩包提取该文件')));
        }
        return;
      }
      toOpen = [extracted];
    }
    final err = await _api.open(toOpen);
    if (err != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    }
  }

  /// APK 安装（root/Shizuku 静默；无特权拉起系统安装器）
  Future<void> _installApk(Map<dynamic, dynamic> e) async {
    final path = e['path'] as String;
    var real = path;
    if (VFArchives.isVirtual(path)) {
      final extracted = await VFArchives.extractFile(path);
      if (extracted == null) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('无法从压缩包提取该 APK')));
        }
        return;
      }
      real = extracted;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('正在安装…')));
    final r = await _api.installApk(real);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          r['ok'] == true
              ? '已发起安装（${r['mode'] == 'ROOT'
                    ? 'root 静默'
                    : r['mode'] == 'SHIZUKU'
                    ? 'Shizuku 静默'
                    : '系统安装器'}）'
              : '安装失败：${r['error']}',
        ),
        duration: const Duration(seconds: 3),
      ),
    );
  }

  /// 哈希校验对话框（带进度百分比）
  Future<void> _showHash(Map<dynamic, dynamic> e) async {
    final path = e['path'] as String;
    final name = e['name'] as String? ?? '';
    final progress = ValueNotifier<double?>(null); // null = 未开始
    final tTap = DateTime.now();
    final progressSub = _api.scanEvents().listen((ev) {
      if (ev['type'] == 'hashProgress') {
        final total = (ev['total'] as num?)?.toDouble() ?? 0;
        final done = (ev['done'] as num?)?.toDouble() ?? 0;
        if (total > 0) progress.value = done / total;
      }
    });
    final progressDialog = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => ValueListenableBuilder<double?>(
        valueListenable: progress,
        builder: (context, pct, _) => AlertDialog(
          title: const Text('校验中…'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              LinearProgressIndicator(value: pct, minHeight: 6),
              const SizedBox(height: 10),
              Text(
                pct == null ? '准备中…' : '已读取 ${(pct * 100).toStringAsFixed(1)}%',
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
    // 返回键可以关掉进度框：记下它是否还开着，校验结束时只关仍然打开的进度框，
    // 否则这次 pop 会把主页本身弹出栈（黑屏）
    var progressOpen = true;
    unawaited(progressDialog.whenComplete(() => progressOpen = false));
    var real = path;
    if (VFArchives.isVirtual(path)) {
      real = await VFArchives.extractFile(path) ?? '';
    }
    final r = real.isEmpty
        ? <String, dynamic>{'ok': false, 'error': '无法从压缩包提取'}
        : await _api.hashFile(real);
    final totalFelt = DateTime.now().difference(tTap).inMilliseconds;
    await progressSub.cancel();
    if (!mounted) return;
    if (progressOpen) Navigator.pop(context); // 关闭进度框
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('校验 · $name', style: const TextStyle(fontSize: 16)),
        content: SelectionArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (r['ok'] == true) ...[
                for (final k in const ['md5', 'sha1', 'sha256'])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          k.toUpperCase(),
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          r[k] as String? ?? '—',
                          style: const TextStyle(
                            fontSize: 12,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ],
                    ),
                  ),
                Text(
                  '读取 ${r['elapsedMs']} ms · 总计 $totalFelt ms'
                  '${totalFelt - ((r['elapsedMs'] as num?)?.toInt() ?? 0) > 200 ? '（含排队/解压 ${totalFelt - ((r['elapsedMs'] as num?)?.toInt() ?? 0)} ms）' : ''}',
                  style: const TextStyle(fontSize: 11),
                ),
              ] else
                Text('校验失败：${r['error']}'),
            ],
          ),
        ),
        actions: [
          if (r['ok'] == true)
            TextButton(
              onPressed: () {
                Clipboard.setData(
                  ClipboardData(
                    text:
                        'MD5: ${r['md5']}\nSHA1: ${r['sha1']}\nSHA256: ${r['sha256']}',
                  ),
                );
                Navigator.pop(context);
              },
              child: const Text('复制全部'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  /// 预览文本文件（压缩包内文件先解压）
  Future<void> _previewText(Map<dynamic, dynamic> e) async {
    var path = e['path'] as String;
    if (VFArchives.isVirtual(path)) {
      final extracted = await VFArchives.extractFile(path);
      if (extracted == null) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('无法从压缩包提取该文件')));
        }
        return;
      }
      path = extracted;
    }
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => TextPreviewPage(path: path)),
    );
  }

  /// 查看图片：列表内左右滑动切换；压缩包内图片先解压再看
  Future<void> _viewImage(Map<dynamic, dynamic> e) async {
    final path = e['path'] as String;
    List<String> images;
    var idx = 0;
    if (VFArchives.isVirtual(path)) {
      final extracted = await VFArchives.extractFile(path);
      if (extracted == null) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('无法从压缩包提取该图片')));
        }
        return;
      }
      images = [extracted];
    } else {
      images = [
        for (final x in _loadedView())
          if (x['isDir'] != true && isImageName(x['name'] as String? ?? ''))
            x['path'] as String,
      ];
      idx = images.indexOf(path);
      if (idx < 0) {
        images = [path];
        idx = 0;
      }
    }
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ImageViewerPage(paths: images, initialIndex: idx),
      ),
    );
  }

  /// 内置播放器打开视频/音频；压缩包内先解压；失败回退系统打开
  Future<void> _openMedia(Map<dynamic, dynamic> e) async {
    var path = e['path'] as String;
    if (VFArchives.isVirtual(path)) {
      final extracted = await VFArchives.extractFile(path);
      if (extracted == null) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(const SnackBar(content: Text('无法从压缩包提取该文件')));
        }
        return;
      }
      path = extracted;
    }
    if (!mounted) return;
    final r = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) => MediaViewerPage(path: path, onExternal: null),
      ),
    );
    if (r == 'external') _openItem(e);
  }

  Future<void> _sharePaths(List<String> paths) async {
    final err = await _api.share(paths);
    if (err != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(err)));
    }
  }

  Future<void> _copyPaths(List<String> paths) async {
    await Clipboard.setData(ClipboardData(text: paths.join('\n')));
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已复制 ${paths.length} 条路径')));
    }
  }

  Future<void> _renameItem(Map<dynamic, dynamic> e) async {
    final path = e['path'] as String;
    final oldName = e['name'] as String? ?? '';
    final ctl = TextEditingController(text: oldName);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重命名'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '新名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final r = await _api.rename(path, ctl.text);
    if (!mounted) return;
    if (r['ok'] == true) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已重命名')));
      _rerun();
    } else {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('重命名失败: ${r['error']}')));
    }
  }

  Future<void> _batchRenameSelected() async {
    if (_selected.isEmpty) return;
    final (items, skipped) = _withoutVirtual(_selectedItems);
    if (skipped > 0) _notify('$_virtualNotice，已跳过 $skipped 项');
    if (items.isEmpty) return;
    final result = await Navigator.push<BatchRenameResult>(
      context,
      MaterialPageRoute(
        builder: (_) => BatchRenamePage(
            paths: items.map((e) => e['path'] as String).toList()),
      ),
    );
    if (!mounted || result?.refresh != true) return;
    _exitSelection();
    _rerun();
  }

  // ---------- 复制/移动 ----------

  Future<void> _transferSelected({required bool move}) async {
    final (items, skipped) = _withoutVirtual(_selectedItems);
    if (skipped > 0) _notify('$_virtualNotice，已跳过 $skipped 项');
    if (items.isEmpty) return;
    final dest = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) => DestPickerPage(
          title: move ? '移动到...' : '复制到...',
          initialDir: _currentDir,
        ),
      ),
    );
    if (dest == null || !mounted) return;
    final paths = items.map((e) => e['path'] as String).toList();
    // 进度提示
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${move ? '移动' : '复制'} ${items.length} 项到 $dest ...'),
          duration: const Duration(seconds: 2),
        ),
      );
    }
    final r = await _api.transfer(paths, dest, move: move);
    if (!mounted) return;
    if (r['ok'] == true) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text("已${move ? '移动' : '复制'} ${r['succeeded']} 项到 $dest"),
        ),
      );
      _exitSelection();
      _rerun();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(opFailureText(r, move ? '移动' : '复制',
              (done, failed) => '部分失败：$done 成功，$failed 失败')),
        ),
      );
      _rerun();
    }
  }

  Future<void> _confirmDelete(List<Map<dynamic, dynamic>> selected) async {
    if (selected.isEmpty) return;
    // 压缩包内条目（虚拟路径）：引擎删不掉却会报成功，剔除后再操作
    final (items, skipped) = _withoutVirtual(selected);
    final note = '$_virtualNotice，已跳过 $skipped 项';
    if (items.isEmpty) {
      _notify(note);
      return;
    }
    final fileCount = items.where((e) => e['isDir'] != true).length;
    final dirCount = items.length - fileCount;
    final names = items.take(5).map((e) => e['name']).join('、');
    final more = items.length > 5 ? ' 等 ${items.length} 项' : '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('永久删除？'),
        content: Text(
          '将删除 $fileCount 个文件、$dirCount 个文件夹：\n$names$more\n\n'
          '${skipped > 0 ? '$note。\n\n' : ''}'
          '此操作不可恢复。',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final r = await _api.delete(items.map((e) => e['path'] as String).toList());
    if (!mounted) return;
    if (r['ok'] == true) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('已删除 ${r['deleted']} 项')));
      _exitSelection();
      _rerun();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(opFailureText(
            r,
            '删除',
            (deleted, failed) =>
                '部分失败：已删 $deleted 项，失败 $failed 项（${r['error'] ?? '部分项目失败'}）',
            doneKey: 'deleted',
          )),
        ),
      );
      _rerun();
    }
  }

  Future<void> _rescan() async {
    if (_scanning) return;
    // 二次确认：全量重建耗时与库规模成正比
    final lastSec = _lastScanMs > 0
        ? '（上次约 ${(_lastScanMs / 1000).toStringAsFixed(0)} 秒）'
        : '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('重建索引？'),
        content: Text(
          '将放弃现有索引并全量重扫$lastSec，'
          '期间搜索结果不更新、文件操作暂不可用。\n当前索引 $_entries 条。',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('开始'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    if (_rootIndex) {
      final r = await _api.hasRoot(); // 刷新 root 状态（可能刚授权）
      setState(() => _root = r);
    }
    // 立即进入扫描态：进度条与计数马上可见，不等首个进度事件
    setState(() {
      _scanning = true;
      _statusLine = '正在启动扫描…';
    });
    await _api.startScan(
      rootIndex: _rootIndex,
      systemIndex: _systemIndex,
      deepData: _deepData,
      compactDb: _compactDb,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _watcherDesiredForeground = true;
      if (_hasPerm == false) {
        _bootstrap(); // 从系统授权页返回后重新检查
      }
      _ensureWatcher();
      _reconcileForeground();
      if (_hasPerm == true && !_isSearching) {
        unawaited(_loadDir(_currentDir, seamless: true));
      }
    } else if (state == AppLifecycleState.paused) {
      _watcherDesiredForeground = false;
      _maybeStopWatcher(); // 退出前台即停，不耗电
    }
  }

  @override
  void dispose() {
    // Widget replacement is not an app-background transition. A retiring page
    // must not stop a watcher just started by its successor; paused owns stop.
    _watcherDesiredForeground = false;
    WidgetsBinding.instance.removeObserver(this);
    _debounce?.cancel();
    _scanEventsSubscription?.cancel();
    _scanEventsSubscription = null;
    _searchCtl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // 根目录 `/` 与内部存储根一样：上面没有目录可回退，返回键直接离开页面
      canPop:
          !_selecting &&
          _appScope == null &&
          !(_currentDir != kSdcard &&
              _currentDir != '/' &&
              !_isSearching),
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selecting) {
          _exitSelection();
        } else if (_appScope != null) {
          _clearAppScope();
        } else {
          _navigateUp();
        }
      },
      child: Scaffold(
        appBar: _buildAppBar(),
        drawer: _selecting ? null : _buildDrawer(),
        body: Column(
          children: [
            if (_hasPerm != true) _permissionCard(),
            if (_scanning || _statusLine.isNotEmpty) _statusCard(),
            _searchEntry(),
            _pathBar(),
            Expanded(child: _listArea()),
            if (_selecting) _selectBottomBar(),
          ],
        ),
      ),
    );
  }

  /// 多选底部操作栏（图标+文字块，横向可滚动）
  Widget _selectBottomBar() {
    final theme = Theme.of(context);
    Widget action(
      IconData icon,
      String label,
      VoidCallback onTap, {
      bool enabled = true,
      Color? color,
    }) {
      final c =
          color ??
          (enabled ? theme.colorScheme.onSurface : theme.disabledColor);
      return SizedBox(
        width: 76,
        child: InkWell(
          onTap: enabled ? onTap : null,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, color: c, size: 22),
              const SizedBox(height: 4),
              Text(
                label,
                style: TextStyle(fontSize: 11, color: c),
                maxLines: 1,
              ),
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
              Expanded(
                child: action(
                  Icons.share,
                  '分享',
                  () => _sharePaths(_selected.toList()),
                  enabled: _allSelectedAreFiles,
                ),
              ),
              Expanded(
                child: action(
                  Icons.content_copy,
                  '复制路径',
                  () => _copyPaths(_selected.toList()),
                ),
              ),
              Expanded(
                child: action(
                  Icons.file_copy_outlined,
                  '复制到',
                  () => _transferSelected(move: false),
                ),
              ),
              Expanded(
                child: action(
                  Icons.drive_file_move_outlined,
                  '移动到',
                  () => _transferSelected(move: true),
                ),
              ),
              Expanded(
                child: action(
                  Icons.drive_file_rename_outline,
                  '重命名',
                  _batchRenameSelected,
                  enabled: _selected.isNotEmpty,
                ),
              ),
              Expanded(
                child: action(
                  Icons.delete,
                  '删除',
                  () => _confirmDelete(_selectedItems),
                  color: theme.colorScheme.error,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  AppBar _buildAppBar() {
    if (_selecting) {
      return AppBar(
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: _exitSelection,
        ),
        title: Text('已选 ${_selected.length} 项'),
        actions: [
          IconButton(
            tooltip: '全选当前列表',
            icon: const Icon(Icons.select_all),
            onPressed: _selectAll,
          ),
          IconButton(
            tooltip: '全不选',
            icon: const Icon(Icons.deselect),
            onPressed: _selectNone,
          ),
          IconButton(
            tooltip: '反选',
            icon: const Icon(Icons.flip),
            onPressed: _invertSelection,
          ),
          IconButton(
            tooltip: '将选中的文件夹加入书签',
            icon: const Icon(Icons.bookmark_add_outlined),
            onPressed: _selectedItems.any((e) => e['isDir'] == true)
                ? _bookmarkSelected
                : null,
          ),
        ],
      );
    }
    final title = _appScope != null
        ? '应用：${_appScope!['label']}'
        : _isSearching
        ? '搜索（$_scopeLabel）'
        : _dirTitle(_currentDir);
    return AppBar(
      // 浏览模式点标题 → 输入路径直接跳转
      title: GestureDetector(
        onTap: _isSearching || _appScope != null ? null : _showPathInput,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                title,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 16),
              ),
            ),
            if (!_isSearching && _appScope == null) ...[
              const SizedBox(width: 4),
              Icon(Icons.edit, size: 13, color: Theme.of(context).hintColor),
            ],
          ],
        ),
      ),
      actions: [
        if (_appScope != null)
          IconButton(
            tooltip: '退出应用检索',
            icon: const Icon(Icons.close),
            onPressed: _clearAppScope,
          ),
        IconButton(
          tooltip: '排序与显示',
          icon: const Icon(Icons.sort),
          onPressed: _showSortPanel,
        ),
        IconButton(
          tooltip: '上一级',
          onPressed:
              (_isSearching ||
                  (_currentDir == kSdcard &&
                      !_root &&
                      !VFArchives.isVirtual(_currentDir)) ||
                  _currentDir == '/')
              ? null
              : _navigateUp,
          icon: const Icon(Icons.arrow_upward),
        ),
      ],
    );
  }

  String _dirTitle(String path) {
    if (path == kSdcard) return '内部存储';
    if (path == '/') return '根目录 /';
    return path.substringAfterLast('/');
  }

  /// 排序/升降序/显示隐藏文件 面板
  Future<void> _showSortPanel() async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, sheetSetState) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Text(
                  '排序方式',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
              _sortOption(sheetSetState, 'name', '名称', Icons.sort_by_alpha),
              _sortOption(sheetSetState, 'size', '大小', Icons.data_usage),
              _sortOption(sheetSetState, 'time', '修改时间', Icons.schedule),
              const Divider(height: 1, indent: 20, endIndent: 20),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 4),
                child: Text(
                  '顺序',
                  style: Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
              _orderOption(
                sheetSetState,
                false,
                '升序（A → Z / 小 → 大）',
                Icons.north,
              ),
              _orderOption(
                sheetSetState,
                true,
                '降序（Z → A / 大 → 小）',
                Icons.south,
              ),
              const Divider(height: 1, indent: 20, endIndent: 20),
              SwitchListTile(
                secondary: const Icon(Icons.visibility_off_outlined),
                title: const Text('显示隐藏文件'),
                subtitle: const Text('以 . 开头的文件与文件夹'),
                value: _showHidden,
                onChanged: (v) {
                  sheetSetState(() {});
                  setState(() => _showHidden = v);
                  _saveShowHidden(v);
                  // 搜索结果按引擎 hideDot 过滤，开关后需重建会话
                  if (_isSearching) _runQuery(_searchCtl.text);
                },
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sortOption(
    StateSetter sheetSetState,
    String key,
    String label,
    IconData icon,
  ) {
    final selected = _sortKey == key;
    return ListTile(
      leading: Icon(
        icon,
        color: selected
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.outline,
      ),
      title: Text(
        label,
        style: TextStyle(
          fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
        ),
      ),
      trailing: Icon(
        selected ? Icons.check_circle : Icons.radio_button_unchecked,
        color: selected
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.outline,
      ),
      onTap: () {
        sheetSetState(() {});
        setState(() => _sortKey = key);
        _saveSort();
        if (_isLazySession) _runQuery(_searchCtl.text);
      },
    );
  }

  Widget _orderOption(
    StateSetter sheetSetState,
    bool desc,
    String label,
    IconData icon,
  ) {
    final selected = _sortDesc == desc;
    return ListTile(
      dense: true,
      leading: Icon(
        icon,
        size: 20,
        color: selected
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.outline,
      ),
      title: Text(label, style: const TextStyle(fontSize: 14)),
      trailing: Icon(
        selected ? Icons.check_circle : Icons.radio_button_unchecked,
        color: selected
            ? Theme.of(context).colorScheme.primary
            : Theme.of(context).colorScheme.outline,
      ),
      onTap: () {
        sheetSetState(() {});
        setState(() => _sortDesc = desc);
        _saveSort();
        if (_isLazySession) _runQuery(_searchCtl.text);
      },
    );
  }

  Future<void> _saveShowHidden(bool v) async {
    final p = await SharedPreferences.getInstance();
    await p.setBool('showHidden', v);
  }

  Widget _buildDrawer() {
    final theme = Theme.of(context);
    void goBrowse(String path) {
      _searchCtl.clear();
      setState(() {
        _appScope = null;
        _results = const [];
      });
      _loadDir(path);
    }

    return Drawer(
      child: SafeArea(
        child: ListView(
          padding: EdgeInsets.zero,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
              child: SizedBox(
                width: double.infinity,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'ViewFile',
                      style: theme.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '索引 $_entries 条',
                      style: theme.textTheme.bodySmall?.copyWith(fontSize: 11),
                    ),
                    if (_lastScanMs > 0)
                      Text(
                        '扫描 ${(_lastScanMs / 1000.0).toStringAsFixed(1)} s · 载入 $_loadMs ms · $_tierName',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontSize: 10,
                        ),
                      ),
                    // 读不了的目录（权限、系统限制）不在索引里：不提示的话，搜不到会被当成没有
                    if (_unreadableDirs > 0)
                      Text(
                        '有 $_unreadableDirs 个目录无法读取，不在索引里',
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontSize: 10,
                          color: theme.colorScheme.error,
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            _drawerItem(
              Icons.home_outlined,
              '内部存储',
              subtitle: kSdcard,
              onTap: () {
                Navigator.pop(context);
                goBrowse(kSdcard);
              },
            ),
            if (_root)
              _drawerItem(
                Icons.memory,
                '根目录 /',
                subtitle: 'root 模式',
                onTap: () {
                  Navigator.pop(context);
                  goBrowse('/');
                },
              ),
            _drawerItem(
              Icons.bookmark_border,
              '书签',
              subtitle: '收藏的快速访问',
              onTap: () async {
                Navigator.pop(context);
                await Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => BookmarksPage(onOpen: goBrowse),
                  ),
                );
              },
            ),
            _drawerItem(
              Icons.apps,
              '按应用检索',
              subtitle: '应用私有数据目录',
              onTap: () async {
                Navigator.pop(context);
                final picked = await Navigator.push<Map<String, dynamic>>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => AppsPage(rootAvailable: _root),
                  ),
                );
                if (picked != null && mounted) {
                  await _openSearch(appScope: picked);
                }
              },
            ),
            _drawerItem(
              Icons.pie_chart_outline,
              '应用数据',
              subtitle: '按包名看占用与最大文件',
              onTap: () async {
                Navigator.pop(context);
                final dir = await Navigator.push<String>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => AppDataPage(rootAvailable: _root),
                  ),
                );
                // 在画像里点了某个文件：跳到它所在的目录。
                if (dir != null && mounted) goBrowse(dir);
              },
            ),
            _drawerItem(
              Icons.analytics_outlined,
              '空间分析',
              subtitle: '按大小可视化',
              onTap: () {
                Navigator.pop(context);
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) =>
                        StorageAnalysisPage(initialPath: _currentDir),
                  ),
                );
              },
            ),
            _drawerItem(
              Icons.find_in_page_outlined,
              '大文件查重',
              subtitle: '找出重复占用',
              onTap: () {
                Navigator.pop(context);
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const DupePage()),
                );
              },
            ),
            _drawerItem(
              Icons.android_outlined,
              'APK 管理',
              subtitle: '清理旧版安装包',
              onTap: () {
                Navigator.pop(context);
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const ApkPage()),
                );
              },
            ),
            const Divider(height: 1),
            _drawerItem(
              Icons.refresh,
              '重建索引',
              onTap: () {
                Navigator.pop(context);
                _rescan();
              },
            ),
            _drawerItem(
              Icons.settings_outlined,
              '设置',
              onTap: () async {
                Navigator.pop(context);
                final changed = await Navigator.push<bool>(
                  context,
                  MaterialPageRoute(builder: (_) => const SettingsPage()),
                );
                if (changed == true) {
                  await _loadPrefs();
                  if (mounted &&
                      await _api.needsRescan(
                        rootIndex: _rootIndex,
                        systemIndex: _systemIndex,
                        deepData: _deepData,
                      )) {
                    _rescan();
                  }
                }
              },
            ),
            _drawerItem(
              Icons.tips_and_updates_outlined,
              '使用提示与已知限制',
              onTap: () {
                Navigator.pop(context);
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const TipsPage()),
                );
              },
            ),
            _drawerItem(
              Icons.info_outline,
              '关于',
              onTap: () {
                Navigator.pop(context);
                showDialog<void>(
                  context: context,
                  builder: (_) => const _AboutBox(),
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  String get _tierName => switch (_tier) {
    'ROOT' => 'root',
    'SHIZUKU' => 'Shizuku',
    _ => '免root',
  };

  /// 紧凑抽屉项：小字号、小图标、弱化副标题
  Widget _drawerItem(
    IconData icon,
    String title, {
    String? subtitle,
    VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      minLeadingWidth: 24,
      leading: Icon(icon, size: 20, color: theme.colorScheme.onSurfaceVariant),
      title: Text(title, style: const TextStyle(fontSize: 13.5)),
      subtitle: subtitle == null
          ? null
          : Text(
              subtitle,
              style: TextStyle(
                fontSize: 10.5,
                color: theme.colorScheme.outline,
              ),
            ),
      onTap: onTap,
    );
  }

  Widget _permissionCard() {
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            const Icon(Icons.folder_open),
            const SizedBox(width: 12),
            const Expanded(
              child: Text(
                '需要“所有文件访问”权限才能建立文件索引',
                style: TextStyle(fontSize: 14),
              ),
            ),
            FilledButton(
              onPressed: _hasPerm == null
                  ? null
                  : () => _api.requestPermission(),
              child: const Text('去授权'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _statusCard() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(
        children: [
          Icon(
            Icons.sync,
            size: 16,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _statusLine.isEmpty ? '正在扫描…' : _statusLine,
              style: Theme.of(context).textTheme.bodySmall,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  /// 搜索入口：点击进入搜索专页（配置范围/大小写/类型/大小/时间）
  Widget _searchEntry() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: InkWell(
        onTap: _hasPerm == true ? _openSearch : null,
        borderRadius: BorderRadius.circular(8),
        child: Container(
          height: 44,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            border: Border.all(color: Theme.of(context).colorScheme.outline),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Icon(
                Icons.search,
                size: 20,
                color: Theme.of(context).colorScheme.outline,
              ),
              const SizedBox(width: 10),
              Text(
                _entries > 0 ? '搜索 $_entries 条索引…' : '等待索引建立…',
                style: TextStyle(
                  fontSize: 14,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// [dir] 非空 = 从“在此文件夹内搜索”进入，搜索范围限定为该文件夹；
  /// 不传则沿用搜索页上次保存的范围
  Future<void> _openSearch({
    String? dir,
    Map<String, dynamic>? appScope,
  }) async {
    _unfocus();
    if (dir != null) {
      // 压缩包内的目录引擎搜不了：退到压缩包所在的真实目录
      if (VFArchives.isVirtual(dir)) {
        final zipParent = VFArchives.splitVirtual(dir)
            .$1
            .substringBeforeLast('/');
        dir = zipParent.isEmpty ? '/' : zipParent;
      } else if (dir.isEmpty) {
        dir = '/';
      }
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => SearchPage(
          initialDir: dir ?? _currentDir,
          folderScope: dir != null,
          appScope: appScope,
          onBrowse: (p) => _loadDir(p),
        ),
      ),
    );
  }

  /// 搜索结果计数条

  /// 面包屑路径条（浏览模式，含压缩包虚拟层级）
  Widget _pathBar() {
    final theme = Theme.of(context);
    final crumbs = <(String, String)>[];

    if (VFArchives.isVirtual(_currentDir)) {
      final (zipPath, inner) = VFArchives.splitVirtual(_currentDir);
      final zipParent = zipPath.substringBeforeLast('/');
      crumbs.add(('..', zipParent.isEmpty ? '/' : zipParent));
      crumbs.add((zipPath.substringAfterLast('/'), '$zipPath!/'));
      var acc = '';
      for (final seg in inner.split('/')) {
        if (seg.isEmpty) continue;
        acc = acc.isEmpty ? seg : '$acc/$seg';
        crumbs.add((seg, '$zipPath!/$acc'));
      }
    } else {
      if (_root) crumbs.add(('/', '/'));
      if (_currentDir == kSdcard || _currentDir.startsWith('$kSdcard/')) {
        crumbs.add(('内部存储', kSdcard));
      }
      if (!_currentDir.startsWith(kSdcard)) {
        // root 区域路径：/data/data/... 等
        var acc = '';
        for (final seg in _currentDir.split('/')) {
          if (seg.isEmpty) continue;
          acc = '$acc/$seg';
          crumbs.add((seg, acc));
        }
      } else {
        var acc = kSdcard;
        for (final seg in _currentDir.substring(kSdcard.length).split('/')) {
          if (seg.isEmpty) continue;
          acc = '$acc/$seg';
          crumbs.add((seg, acc));
        }
      }
    }
    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        children: [
          for (var i = 0; i < crumbs.length; i++)
            Row(
              children: [
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 2),
                    child: Icon(
                      Icons.chevron_right,
                      size: 16,
                      color: theme.colorScheme.outline,
                    ),
                  ),
                ActionChip(
                  visualDensity: VisualDensity.compact,
                  label: Text(
                    crumbs[i].$1,
                    style: i == crumbs.length - 1
                        ? TextStyle(
                            color: theme.colorScheme.primary,
                            fontWeight: FontWeight.bold,
                          )
                        : null,
                  ),
                  onPressed: () => _loadDir(crumbs[i].$2),
                ),
              ],
            ),
        ],
      ),
    );
  }

  /// 当前视图的排序副本（浏览模式文件夹置顶；搜索结果纯按所选键；隐藏文件过滤）
  List<Map<dynamic, dynamic>> _sortedView() {
    final list = _displayList
        .where(
          (e) => _showHidden || !((e['name'] as String? ?? '').startsWith('.')),
        )
        .toList();
    int sizeOf(Map<dynamic, dynamic> e) => e['isDir'] == true
        ? ((e['dirSize'] as num?)?.toInt() ?? 0)
        : ((e['size'] as num?)?.toInt() ?? 0);
    int cmp(Map<dynamic, dynamic> a, Map<dynamic, dynamic> b) {
      switch (_sortKey) {
        case 'size':
          return sizeOf(a).compareTo(sizeOf(b));
        case 'time':
          return (((a['mtime'] as num?)?.toInt() ?? 0)).compareTo(
            ((b['mtime'] as num?)?.toInt() ?? 0),
          );
        default:
          return ((a['name'] as String? ?? '').toLowerCase()).compareTo(
            (b['name'] as String? ?? '').toLowerCase(),
          );
      }
    }

    final searching = _isSearching;
    list.sort((a, b) {
      if (!searching) {
        final ad = a['isDir'] == true, bd = b['isDir'] == true;
        if (ad != bd) return ad ? -1 : 1;
      }
      final c = cmp(a, b);
      return _sortDesc ? -c : c;
    });
    return list;
  }

  static String _dirTrailing(Map<dynamic, dynamic> e) {
    final n = (e['dirCount'] as num?)?.toInt();
    final s = (e['dirSize'] as num?)?.toInt();
    if (n == null || s == null) return '[文件夹]';
    return '$n 项 · ${fmtSize(s)}';
  }

  Widget _listArea() {
    if (_isSearching) {
      // 懒加载会话：总数即时，滚动按需取页
      if (_isLazySession) {
        if (_sessTotal == 0) {
          return Center(
            child: Text('无匹配结果', style: Theme.of(context).textTheme.bodySmall),
          );
        }
        return ListView.builder(
          itemCount: _sessTotal,
          itemExtent: 60,
          itemBuilder: (context, i) {
            final row = _lazyRowAt(i);
            if (row == null) return _skeletonTile();
            return _tile(row, browsing: false);
          },
        );
      }
      if (_results.isEmpty) {
        return Center(
          child: Text('无匹配结果', style: Theme.of(context).textTheme.bodySmall),
        );
      }
      final view = _sortedView();
      return ListView.builder(
        itemCount: view.length,
        itemExtent: 60,
        itemBuilder: (context, i) => _tile(view[i], browsing: false),
      );
    }
    // 浏览模式
    if (_loadingDir) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_dirError != null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(_dirError!, style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            FilledButton.tonal(
              onPressed: () => _loadDir(_currentDir),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }
    if (_dirEntries.isEmpty) {
      // 扫描进行中 ≠ 空文件夹：明确告知构建中，别误导
      if (_scanning || _entries == 0) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 28,
                height: 28,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              const SizedBox(height: 12),
              Text('正在构建索引…', style: Theme.of(context).textTheme.bodySmall),
              Text(
                '当前目录内容即刻可用，索引完成后搜索生效',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(fontSize: 11),
              ),
            ],
          ),
        );
      }
      return Center(
        child: Text('空文件夹', style: Theme.of(context).textTheme.bodySmall),
      );
    }
    final view = _sortedView();
    return ListView.builder(
      itemCount: view.length,
      itemExtent: 60,
      itemBuilder: (context, i) => _tile(view[i], browsing: true),
    );
  }

  /// 懒加载占位行
  Widget _skeletonTile() {
    final theme = Theme.of(context);
    return ListTile(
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
  }

  /// 把多选中选中的文件夹批量加入书签
  Future<void> _bookmarkSelected() async {
    final dirs = _selectedItems
        .where((e) => e['isDir'] == true)
        .map((e) => e['path'] as String)
        .toList();
    if (dirs.isEmpty) return;
    var n = 0;
    for (final d in dirs) {
      if (await Bookmarks.add(d)) n++;
    }
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('已加入书签 $n 个文件夹')));
    _exitSelection();
  }

  /// 收起键盘并让搜索框失焦（跳转子页/打开面板前调用，
  /// 否则返回时焦点自动还给搜索框、键盘会再次弹起）
  void _unfocus() => FocusManager.instance.primaryFocus?.unfocus();

  /// 搜索结果名高亮：命中关键词加底色（语法 token 不参与）
  List<InlineSpan> _nameSpans(String name) {
    final spans = <InlineSpan>[TextSpan(text: name)];
    final q = _searchCtl.text.trim().toLowerCase();
    if (q.isEmpty) return spans;
    final tokens = q
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty && _isNameToken(t))
        .toList();
    if (tokens.isEmpty) return spans;
    final lower = name.toLowerCase();
    final ranges = <(int, int)>[];
    for (final t in tokens) {
      var from = 0;
      while (true) {
        final i = lower.indexOf(t, from);
        if (i < 0) break;
        ranges.add((i, i + t.length));
        from = i + t.length;
      }
    }
    if (ranges.isEmpty) return spans;
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(int, int)>[ranges.first];
    for (final r in ranges.skip(1)) {
      if (r.$1 <= merged.last.$2) {
        merged[merged.length - 1] = (
          merged.last.$1,
          r.$2 > merged.last.$2 ? r.$2 : merged.last.$2,
        );
      } else {
        merged.add(r);
      }
    }
    final hl = Theme.of(context).colorScheme.primary.withValues(alpha: 0.28);
    final out = <InlineSpan>[];
    var pos = 0;
    for (final (s, e) in merged) {
      if (s > pos) out.add(TextSpan(text: name.substring(pos, s)));
      out.add(
        TextSpan(
          text: name.substring(s, e),
          style: TextStyle(backgroundColor: hl, fontWeight: FontWeight.w600),
        ),
      );
      pos = e;
    }
    if (pos < name.length) out.add(TextSpan(text: name.substring(pos)));
    return out;
  }

  /// 与引擎 SearchQueryParser 对齐的简化判定：是否为名称关键词
  static bool _isNameToken(String t) {
    if (RegExp(
      r'^[<>]=?\d+(\.\d+)?(b|kb|mb|gb)$',
      caseSensitive: false,
    ).hasMatch(t)) {
      return false;
    }
    if (RegExp(
      r'^\d+(\.\d+)?(b|kb|mb|gb)\.\.\d+(\.\d+)?(b|kb|mb|gb)$',
      caseSensitive: false,
    ).hasMatch(t)) {
      return false;
    }
    if (RegExp(r'^[<>]=?\d{4}(-\d{2})?(-\d{2})?$').hasMatch(t)) return false;
    if (const {
      'today',
      'yesterday',
      'thisweek',
      'thismonth',
      'thisyear',
    }.contains(t.toLowerCase())) {
      return false;
    }
    return true;
  }

  /// 把搜索范围限定到某文件夹（跳转搜索专页）
  void _scopeToFolder(String dir) {
    if (dir.isEmpty) return;
    _openSearch(dir: dir);
  }

  Widget _tile(Map<dynamic, dynamic> e, {required bool browsing}) {
    final theme = Theme.of(context);
    final isDir = e['isDir'] == true;
    final path = e['path'] as String? ?? '';
    final name = e['name'] as String? ?? '';
    final (label, icon, color) = describe(
      name,
      isDir,
      folderColor: theme.colorScheme.primary,
    );
    final selected = _selected.contains(path);
    final compactPath = TextStyle(
      fontSize: 11,
      height: 1.15,
      color: theme.colorScheme.outline,
    );
    // 缩略图（非多选、图片、无特权路径读不了时报错兜底成图标）
    final thumb = !_selecting && !isDir && isImageName(name);

    return ListTile(
      dense: true,
      // selected 时 ListTile 只认 selectedTileColor（tileColor 被忽略）
      selectedTileColor: theme.colorScheme.primary.withValues(alpha: 0.25),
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
          // 与缩略图同尺寸的图标盒：避免两种行高导致文本基线错位
          : SizedBox(
              width: 42,
              height: 42,
              child: Center(child: Icon(icon, color: color)),
            ),
      title: Text.rich(
        TextSpan(
          children: browsing ? null : _nameSpans(name),
          text: browsing ? name : null,
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: browsing
          ? Text(
              fmtDate(((e['mtime'] as num?)?.toInt() ?? 0)),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: compactPath,
            )
          : GestureDetector(
              // 点路径：把搜索范围限定到该文件所在文件夹（Everything 式逐层收敛）
              onTap: () =>
                  _scopeToFolder(path.substring(0, path.lastIndexOf('/'))),
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: compactPath,
                    ),
                  ),
                  Icon(
                    Icons.filter_alt,
                    size: 11,
                    color: theme.colorScheme.outline,
                  ),
                ],
              ),
            ),
      trailing: _selecting
          ? null
          : isDir
          ? Text(_dirTrailing(e), style: theme.textTheme.bodySmall)
          : Text(
              fmtSize(((e['size'] as num?)?.toInt() ?? 0)),
              style: theme.textTheme.bodySmall,
            ),
      selected: selected,
      onTap: () {
        if (_selecting) {
          _toggle(path);
        } else if (isDir && browsing) {
          _unfocus();
          _loadDir(path);
        } else if (isDir &&
            _appScope != null &&
            _searchCtl.text.trim().isEmpty) {
          // 应用检索默认视图：点目录入口 → 进入普通浏览
          _unfocus();
          setState(() => _appScope = null);
          _loadDir(path);
        } else if (!isDir && browsing && VFArchives.isBrowsableArchive(name)) {
          // 浏览模式点 zip/rar：进入压缩包虚拟层级
          _unfocus();
          _loadDir('$path!/');
        } else if (!isDir && isImageName(name)) {
          _unfocus();
          _viewImage(e);
        } else if (!isDir && (isVideoName(name) || isAudioName(name))) {
          _unfocus();
          _openMedia(e);
        } else if (!isDir && isTextLikeName(name)) {
          _unfocus();
          _previewText(e);
        } else {
          _unfocus();
          _showDetail(e);
        }
      },
      onLongPress: () =>
          _selecting ? _rangeSelectTo(path) : _enterSelection(path),
    );
  }

  Future<void> _showDetail(Map<dynamic, dynamic> e) async {
    final isDir = e['isDir'] == true;
    final path = e['path'] as String? ?? '';
    final name = e['name'] as String? ?? '';
    final bookmarked = path.isNotEmpty && await Bookmarks.contains(path);
    if (!mounted) return;
    final (label, icon, color) = describe(
      name,
      isDir,
      folderColor: Theme.of(context).colorScheme.primary,
    );
    final dirCount = (e['dirCount'] as num?)?.toInt();
    final dirSize = (e['dirSize'] as num?)?.toInt();
    final isImage = !isDir && isImageName(name);
    final isZip = !isDir && VFArchives.isBrowsableArchive(name);
    final isMedia = !isDir && (isVideoName(name) || isAudioName(name));
    final isApk =
        !isDir &&
        const {
          'apk',
          'xapk',
          'apks',
        }.contains(name.substring(name.lastIndexOf('.') + 1).toLowerCase());
    final isText = !isDir && isTextLikeName(name);
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(icon, color: color),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      name,
                      style: Theme.of(context).textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              // 文本均可长按选中复制
              SelectionArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '类型：$label${isDir ? '' : ' · ${fmtSize(((e['size'] as num?)?.toInt() ?? 0))}'}',
                    ),
                    if (isDir) ...[
                      const SizedBox(height: 6),
                      Text(
                        '子项：${dirCount != null ? '$dirCount 项' : '—'}'
                        ' · 总大小：${dirSize != null ? fmtSize(dirSize) : '—'}',
                      ),
                    ],
                    const SizedBox(height: 6),
                    Text(
                      '修改时间：${fmtDate(((e['mtime'] as num?)?.toInt() ?? 0))}',
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '路径：$path',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              // 操作块：整块可点
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: [
                  if (isDir)
                    _detailAction(Icons.subdirectory_arrow_right, '进入文件夹', () {
                      Navigator.pop(context);
                      _searchCtl.clear();
                      setState(() {
                        _appScope = null;
                        _results = const [];
                      });
                      _loadDir(path);
                    }),
                  if (!isDir && path.isNotEmpty)
                    _detailAction(Icons.filter_alt, '在此文件夹内搜索', () {
                      Navigator.pop(context);
                      _openSearch(
                        dir: path.substring(0, path.lastIndexOf('/')),
                      );
                    }),
                  if (isDir && path.isNotEmpty)
                    _detailAction(
                      bookmarked ? Icons.bookmark : Icons.bookmark_border,
                      bookmarked ? '已收藏' : '收藏',
                      () async {
                        Navigator.pop(context);
                        final messenger = ScaffoldMessenger.of(context);
                        final added = await Bookmarks.toggle(path);
                        messenger.showSnackBar(
                          SnackBar(
                            content: Text(added ? '已加入书签' : '已移出书签'),
                            duration: const Duration(seconds: 1),
                          ),
                        );
                      },
                    ),
                  if (isZip)
                    _detailAction(Icons.folder_zip, '浏览压缩包', () {
                      Navigator.pop(context);
                      _searchCtl.clear();
                      setState(() {
                        _appScope = null;
                        _results = const [];
                      });
                      _loadDir('$path!/');
                    }),
                  if (!isDir && isImage)
                    _detailAction(Icons.image, '查看', () {
                      Navigator.pop(context);
                      _viewImage(e);
                    }),
                  if (!isDir && isText)
                    _detailAction(Icons.description, '预览', () {
                      Navigator.pop(context);
                      _previewText(e);
                    }),
                  if (isMedia)
                    _detailAction(Icons.play_circle, '播放', () {
                      Navigator.pop(context);
                      _openMedia(e);
                    }),
                  if (isApk)
                    _detailAction(Icons.install_mobile, '安装', () {
                      Navigator.pop(context);
                      _installApk(e);
                    }),
                  if (!isDir)
                    _detailAction(Icons.fingerprint, '校验', () {
                      Navigator.pop(context);
                      _showHash(e);
                    }),
                  if (!isDir && !isImage)
                    _detailAction(Icons.open_in_new, '打开', () {
                      Navigator.pop(context);
                      _openItem(e);
                    }),
                  if (!isDir)
                    _detailAction(Icons.share, '分享', () {
                      Navigator.pop(context);
                      _sharePaths([path]);
                    }),
                  _detailAction(Icons.drive_file_rename_outline, '重命名', () {
                    Navigator.pop(context);
                    _renameItem(e);
                  }),
                  _detailAction(Icons.content_copy, '复制路径', () {
                    Navigator.pop(context);
                    _copyPaths([path]);
                  }),
                  _detailAction(
                    Icons.delete_outline,
                    '删除',
                    () {
                      Navigator.pop(context);
                      _confirmDelete([e]);
                    },
                    color: Theme.of(context).colorScheme.error,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 详情面板的块状操作按钮（整个色块都是点击区）
  Widget _detailAction(
    IconData icon,
    String label,
    VoidCallback onTap, {
    Color? color,
  }) {
    return FilledButton.tonal(
      style: FilledButton.styleFrom(
        foregroundColor: color,
        backgroundColor: color?.withValues(alpha: 0.12),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      ),
      onPressed: onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [Icon(icon, size: 18), const SizedBox(width: 6), Text(label)],
      ),
    );
  }
}

/// 关于对话框：版本号取已安装应用的 versionName（打开时才向原生读取），
/// 读不到时回退到内置版本号
class _AboutBox extends StatefulWidget {
  const _AboutBox();

  @override
  State<_AboutBox> createState() => _AboutBoxState();
}

class _AboutBoxState extends State<_AboutBox> {
  // 读取中或读不到时为 null：对话框不显示版本一行。宁可不说，也不显示一个错的版本号。
  String? _version;

  @override
  void initState() {
    super.initState();
    EngineApi().appVersion().then((v) {
      if (mounted) {
        setState(() => _version = (v == null || v.isEmpty) ? null : v);
      }
    }, onError: (Object _) {
      if (mounted) setState(() => _version = null);
    });
  }

  @override
  Widget build(BuildContext context) => AboutDialog(
    applicationName: 'ViewFile',
    applicationVersion: _version,
    applicationLegalese: 'Android 上的 Everything：即时文件搜索 + 文件管理',
  );
}

extension _StrX on String {
  String substringBeforeLast(String sep) {
    final i = lastIndexOf(sep);
    return i <= 0 ? '' : substring(0, i);
  }

  String substringAfterLast(String sep) {
    final i = lastIndexOf(sep);
    return i < 0 ? this : substring(i + 1);
  }
}
