import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'core/desktop_control.dart';
import 'core/viewfile_core.dart';
import 'ui/design.dart';
import 'ui/file_workspace.dart';
import 'ui/quick_actions.dart';
import 'ui/snapshot_workspace.dart';
import 'ui/space_workspace.dart';

void main(List<String> arguments) =>
    runApp(ViewFileApp(controlEnabled: arguments.contains('--mcp')));

class ViewFileApp extends StatefulWidget {
  const ViewFileApp({
    super.key,
    this.adb,
    this.store,
    this.controlEnabled = false,
  });

  final DesktopAdb? adb;
  final DesktopSnapshotStore? store;
  final bool controlEnabled;

  @override
  State<ViewFileApp> createState() => _ViewFileAppState();
}

class _ViewFileAppState extends State<ViewFileApp> {
  late final DesktopSnapshotStore _store;
  ThemeMode _appearance = ThemeMode.system;
  int _appearanceIntent = 0;

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? DesktopSnapshotStore();
    unawaited(_loadAppearance());
  }

  Future<void> _loadAppearance() async {
    final intent = _appearanceIntent;
    try {
      final saved = await _store.loadAppearance();
      if (!mounted || intent != _appearanceIntent) return;
      setState(
        () => _appearance = switch (saved) {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        },
      );
    } catch (error) {
      debugPrint('ViewFile appearance read failed: $error');
    }
  }

  Future<void> _setAppearance(ThemeMode mode) async {
    _appearanceIntent++;
    if (mode == _appearance) return;
    setState(() => _appearance = mode);
    try {
      await _store.saveAppearance(mode.name);
    } catch (error) {
      debugPrint('ViewFile appearance save failed: $error');
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ViewFile',
      theme: viewFileTheme(),
      darkTheme: viewFileTheme(dark: true),
      themeMode: _appearance,
      themeAnimationDuration: Duration.zero,
      debugShowCheckedModeBanner: false,
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: _DesktopHome(
        adb: widget.adb,
        store: _store,
        appearance: _appearance,
        onAppearance: _setAppearance,
        controlEnabled: widget.controlEnabled,
      ),
    );
  }
}

class _DesktopHome extends StatefulWidget {
  const _DesktopHome({
    this.adb,
    required this.store,
    required this.appearance,
    required this.onAppearance,
    required this.controlEnabled,
  });

  final DesktopAdb? adb;
  final DesktopSnapshotStore store;
  final ThemeMode appearance;
  final Future<void> Function(ThemeMode) onAppearance;
  final bool controlEnabled;

  @override
  State<_DesktopHome> createState() => _DesktopHomeState();
}

class _DesktopHomeState extends State<_DesktopHome> {
  late final DesktopSnapshotStore _store;
  late DesktopAdb _adb;
  late DesktopSync _sync;
  late final AppLifecycleListener _lifecycle;
  final _fileWorkspace = GlobalKey<FileWorkspaceState>();
  Future<DesktopControlServer?>? _control;
  Timer? _timer;
  Future<void>? _attachment;
  Future<void>? _shutdownWork;
  bool _closing = false;
  Timer? _discoveryTimer;
  Future<void>? _discovery;
  bool _discoveryRequested = false;
  bool _syncRequested = false;
  bool _switchingAdb = false;
  List<DesktopDevice> _devices = [];
  List<DesktopSnapshotSummary> _history = [];
  String? _serial;
  String? _manualSerial;
  DesktopDevice? _indexedDevice;
  DesktopIndex? _liveIndex;
  int? _seenContentRevision;
  DesktopSnapshot? _snapshot;
  DesktopSnapshot? _cachedFallback;
  DateTime? _lastUpdate;
  String _health = '正在查找设备';
  String? _detail;
  bool _reading = false;
  bool _saving = false;
  bool _online = false;
  bool _holdAutoConnect = false;
  bool _showingQuickActions = false;
  bool? _compactSidebar;
  int _workspace = 1;
  int _folder = 0;
  String _folderPath = '/';
  int _spaceFolder = 0;
  Object? _pinnedScope;
  List<String> _pinnedPaths = const [];
  Object? _requestedPinnedSource;
  String? _requestedPinnedPath;
  int _pinnedPathRequest = 0;

  DesktopDevice? get _chosen =>
      _devices.where((item) => item.serial == _serial).firstOrNull;
  DesktopSnapshot? get _activeSnapshot =>
      _snapshot ?? (_liveIndex == null ? _cachedFallback : null);
  DesktopIndex? get _activeIndex => _activeSnapshot?.index ?? _liveIndex;
  Object get _source =>
      _activeSnapshot?.summary.path ??
      (_indexedDevice?.serial, _liveIndex?.epoch);
  String? get _locationSerial =>
      _activeSnapshot?.summary.serial ?? _indexedDevice?.serial;
  Object get _locationScope => switch (_locationSerial) {
    final String serial when serial.isNotEmpty => ('device', serial),
    _ => _source,
  };
  DesktopDevice? get _entryActions {
    final target = _chosen;
    return _activeSnapshot == null &&
            _online &&
            _indexedDevice?.serial == target?.serial &&
            target?.ready == true
        ? target
        : null;
  }

  @override
  void initState() {
    super.initState();
    _store = widget.store;
    _adb = widget.adb ?? DesktopAdb();
    _sync = DesktopSync(_adb);
    _lifecycle = AppLifecycleListener(onExitRequested: _onExitRequested);
    if (widget.controlEnabled) {
      _control =
          DesktopControlServer.start(
            settingsDirectory: _store.settingsDirectory,
            run: _runControlAction,
          ).then<DesktopControlServer?>(
            (server) => server,
            onError: (Object error) {
              debugPrint('ViewFile MCP bridge could not start: $error');
              return null;
            },
          );
    }
    unawaited(_loadHistory());
    unawaited(_cycle(forceDiscovery: true));
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    unawaited(_shutDown());
    super.dispose();
  }

  Future<AppExitResponse> _onExitRequested() async {
    await _shutDown();
    return AppExitResponse.exit;
  }

  Future<void> _shutDown() {
    _closing = true;
    _timer?.cancel();
    _discoveryTimer?.cancel();
    return _shutdownWork ??= () async {
      final pending = _attachment;
      final closing = _sync.close();
      _liveIndex?.disposeSearch();
      _activeSnapshot?.index.disposeSearch();
      await Future.wait<void>([
        closing.catchError((Object _) {}),
        if (pending != null) pending.catchError((Object _) {}),
        _stopDesktopControl(),
      ]);
    }();
  }

  Future<void> _stopDesktopControl() async {
    final control = await _control;
    try {
      await control?.close();
    } catch (error) {
      debugPrint('ViewFile MCP bridge cleanup failed: $error');
    }
  }

  static const _controlWorkspaces = {'files': 1, 'space': 0, 'snapshots': 2};

  Map<String, Object?> _controlStatus() {
    final snapshot = _activeSnapshot;
    final index = _activeIndex;
    return {
      'workspace': _controlWorkspaces.keys.firstWhere(
        (name) => _controlWorkspaces[name] == _workspace,
      ),
      'health': _health,
      'detail': _detail,
      'online': _online,
      'syncPaused': _holdAutoConnect,
      'selectedSerial': _serial,
      'devices': [
        for (final device in _devices)
          {
            'serial': device.serial,
            'model': device.model,
            'state': device.state,
          },
      ],
      'source': index == null
          ? null
          : {
              'kind': snapshot == null ? 'device' : 'snapshot',
              'name': snapshot?.summary.name ?? _indexedDevice?.model,
              'entries': index.length,
              'revision': index.contentRevision,
              'path': _folderPath,
            },
    };
  }

  Future<FileWorkspaceState> _controlFileWorkspace() async {
    if (_activeIndex == null) throw StateError('请先连接手机或打开快照。');
    final source = _source;
    if (_workspace != 1) setState(() => _workspace = 1);
    await WidgetsBinding.instance.endOfFrame.timeout(
      const Duration(seconds: 4),
    );
    final workspace = _fileWorkspace.currentState;
    if (!mounted ||
        _closing ||
        _workspace != 1 ||
        _source != source ||
        workspace == null) {
      throw StateError('文件工作区已切换，请重试。');
    }
    return workspace;
  }

  Future<Object?> _runControlAction(
    String action,
    Map<String, dynamic> args,
  ) async {
    if (!mounted || _closing) throw StateError('ViewFile 正在退出。');

    String stringArgument(String name, {bool allowEmpty = false}) {
      final value = args[name];
      if (value is! String ||
          value.length > 4096 ||
          (!allowEmpty && value.isEmpty)) {
        throw FormatException('Invalid $name.');
      }
      return value;
    }

    switch (action) {
      case 'status':
        return _controlStatus();
      case 'detectDevices':
        await _refreshDevices();
        return _controlStatus();
      case 'selectDevice':
        final serial = stringArgument('serial');
        if (!_devices.any((device) => device.serial == serial)) {
          throw StateError('当前未发现此设备，请先检测设备。');
        }
        _choose(serial);
        return _controlStatus();
      case 'switchWorkspace':
        final workspace = _controlWorkspaces[stringArgument('workspace')];
        if (workspace == null) {
          throw const FormatException('Unknown workspace.');
        }
        setState(() => _workspace = workspace);
        return _controlStatus();
      case 'openPath':
        final path = stringArgument('path');
        final workspace = await _controlFileWorkspace();
        return {'path': workspace.openControlPath(path)};
      case 'search':
        final query = stringArgument('query', allowEmpty: true);
        final limit = args['limit'] ?? 20;
        if (limit is! int || limit < 1 || limit > 50) {
          throw const FormatException('Limit must be from 1 to 50.');
        }
        final workspace = await _controlFileWorkspace();
        return workspace.runControlSearch(query, limit);
      default:
        throw const FormatException('Unknown control action.');
    }
  }

  String _brief(Object error) {
    final text = error.toString();
    return text.replaceFirst(
      RegExp(r'^(Exception|Bad state|FormatException):\s*'),
      '',
    );
  }

  Future<void> _loadHistory() async {
    try {
      final items = await _store.list();
      if (!mounted) return;
      setState(() => _history = items);
      if (items.isNotEmpty && _liveIndex == null && _snapshot == null) {
        final fallback = await _store.open(items.first.path);
        if (mounted && _liveIndex == null && _snapshot == null) {
          setState(() => _cachedFallback = fallback);
        }
      }
    } catch (error) {
      if (mounted) setState(() => _detail = '无法读取快照：${_brief(error)}');
    }
  }

  Future<void> _refreshDevices({bool force = true}) {
    if (!mounted || _closing || _switchingAdb) return Future.value();
    if (_discovery case final pending?) {
      _discoveryRequested |= force;
      return pending;
    }
    _discoveryTimer?.cancel();
    final completion = Completer<void>();
    _discovery = completion.future;
    unawaited(_discoverDevices(completion));
    return completion.future;
  }

  Future<void> _discoverDevices(Completer<void> completion) async {
    try {
      do {
        _discoveryRequested = false;
        final adb = _adb;
        try {
          final next = await adb.devices();
          if (mounted && !_closing && !_switchingAdb && identical(adb, _adb)) {
            _applyDiscoveredDevices(next);
          }
        } catch (error) {
          if (mounted &&
              !_closing &&
              !_switchingAdb &&
              identical(adb, _adb) &&
              !_online) {
            final detail = _brief(error);
            if (_health != '连接异常' || _detail != detail) {
              setState(() {
                _health = '连接异常';
                _detail = detail;
              });
            }
          }
        }
      } while (_discoveryRequested && mounted && !_closing && !_switchingAdb);
    } finally {
      _discovery = null;
      if (mounted && !_closing && !_switchingAdb) {
        _discoveryTimer = Timer(
          _chosen?.ready == true
              ? const Duration(seconds: 3)
              : const Duration(milliseconds: 1250),
          () => unawaited(_refreshDevices(force: false)),
        );
      }
      completion.complete();
    }
  }

  void _applyDiscoveredDevices(List<DesktopDevice> next) {
    final previous = _chosen;
    final retained = next
        .where((device) => device.serial == _serial)
        .firstOrNull;
    final ready = next.where((device) => device.ready).toList();
    final selected =
        retained != null && (retained.ready || retained.serial == _manualSerial)
        ? retained
        : ready.length == 1
        ? ready.single
        : retained ?? (next.length == 1 ? next.single : null);
    final changed =
        next.length != _devices.length ||
        !next.indexed.every((item) {
          final old = _devices[item.$1];
          final current = item.$2;
          return old.sameTransport(current) &&
              old.model == current.model &&
              old.state == current.state;
        });
    final transportChanged = previous?.ready == true
        ? selected?.ready != true || !previous!.sameTransport(selected!)
        : selected?.ready == true;
    final health = _holdAutoConnect
        ? '已暂停同步'
        : selected?.ready != true
        ? _deviceMessage(selected, count: next.length)
        : transportChanged
        ? '连接 ${selected!.model}'
        : _health;
    if (changed ||
        transportChanged ||
        selected?.serial != _serial ||
        health != _health) {
      setState(() {
        _devices = next;
        _serial = selected?.serial;
        if (retained == null) _manualSerial = null;
        if (transportChanged || (_health == '连接异常' && health != _health)) {
          _online = false;
          _detail = null;
        }
        _health = health;
      });
    }
    if (transportChanged) {
      _syncRequested = true;
      unawaited(_cycle());
    }
  }

  bool _isCurrentTarget(DesktopDevice target) {
    final chosen = _chosen;
    return !_holdAutoConnect &&
        chosen != null &&
        chosen.ready &&
        chosen.sameTransport(target);
  }

  Future<void> _cycle({bool forceDiscovery = false}) async {
    if (forceDiscovery) await _refreshDevices();
    if (!mounted || _closing || _switchingAdb || _reading) return;
    _timer?.cancel();
    _reading = true;
    _syncRequested = false;
    final started = DateTime.now();
    final target = _chosen;
    var nextDelay = const Duration(milliseconds: 1850);

    try {
      if (target == null || !_isCurrentTarget(target)) {
        if (_sync.device != null) await _sync.close();
        if (!mounted || _closing) return;
        final current = _chosen;
        if (current != null && _isCurrentTarget(current)) return;
        final health = _holdAutoConnect ? '已暂停同步' : _deviceMessage(current);
        if (_online || (health != _health && _health != '连接异常')) {
          setState(() {
            _online = false;
            _health = health;
          });
        }
        return;
      }
      final attached = _sync.device;
      if (attached == null || !attached.sameTransport(target)) {
        final health = '连接 ${target.model}';
        if (_health != '等待安装手机端' &&
            (_online || _health != health || _detail != null)) {
          setState(() {
            _online = false;
            _health = health;
            _detail = null;
          });
        }
        final attachment = _sync.attach(target);
        _attachment = attachment;
        try {
          await attachment;
        } finally {
          if (identical(_attachment, attachment)) _attachment = null;
        }
        if (!mounted || _closing || !_isCurrentTarget(target)) return;
      }
      final result = await _sync.poll();
      if (!mounted || _closing || !_isCurrentTarget(target)) return;

      final online = const {'full', 'delta', 'same'}.contains(result.mode);
      final health = switch (result.mode) {
        'waiting' => '等待手机索引',
        'error' => '同步异常',
        'detached' => '设备已断开',
        _ => 'USB 在线',
      };
      final detail = online || result.message.trim().isEmpty
          ? null
          : result.message;
      final data = result.index;
      final updated =
          online &&
          data != null &&
          (!identical(_liveIndex, data) ||
              _seenContentRevision != data.contentRevision ||
              _lastUpdate == null ||
              _indexedDevice?.serial != target.serial);
      if (online) {
        final elapsed = DateTime.now().difference(started);
        nextDelay =
            result.mode == 'same' && elapsed < const Duration(milliseconds: 600)
            ? const Duration(milliseconds: 420)
            : const Duration(milliseconds: 140);
      }
      if (!updated &&
          online == _online &&
          health == _health &&
          detail == _detail) {
        return;
      }

      setState(() {
        _health = health;
        _detail = detail;
        _online = online;
        if (updated) {
          final replace =
              _indexedDevice?.serial != target.serial ||
              _liveIndex?.epoch != data.epoch;
          if (!identical(_liveIndex, data)) _liveIndex?.disposeSearch();
          _indexedDevice = target;
          _liveIndex = data;
          _seenContentRevision = data.contentRevision;
          _lastUpdate = DateTime.now();
          if (replace && _snapshot == null) {
            _resetFolders();
          } else if (_snapshot == null) {
            // A deleted entry's ID can be reused within the same live index.
            final resolved = data.idOfPath(_folderPath);
            _folder = data.entries[resolved]?.isDirectory == true
                ? resolved!
                : 0;
            if (_folder == 0) _folderPath = '/';
            if (_spaceFolder != 0 &&
                data.entries[_spaceFolder]?.isDirectory != true) {
              _spaceFolder = 0;
            }
          }
        }
      });
    } catch (error) {
      if (mounted && !_closing && target != null && _isCurrentTarget(target)) {
        await _sync.close();
      }
      if (mounted && !_closing && target != null && _isCurrentTarget(target)) {
        final detail = _brief(error);
        final needsCompanion = error is DesktopCompanionMissing;
        final health = needsCompanion ? '等待安装手机端' : '连接异常';
        if (needsCompanion) nextDelay = const Duration(seconds: 6);
        if (_online || _health != health || detail != _detail) {
          setState(() {
            _online = false;
            _health = health;
            _detail = detail;
          });
        }
      }
    } finally {
      _reading = false;
      if (mounted &&
          !_closing &&
          !_switchingAdb &&
          (_syncRequested || (!_holdAutoConnect && _chosen?.ready == true))) {
        _timer = Timer(
          _syncRequested ? Duration.zero : nextDelay,
          () => unawaited(_cycle()),
        );
      }
    }
  }

  String _deviceMessage(DesktopDevice? target, {int? count}) {
    if (target?.state == 'unauthorized') return '请在手机授权 USB 调试';
    if (target?.state == 'offline') return '手机离线';
    if ((count ?? _devices.length) > 1 && target == null) return '请选择设备';
    return '未连接设备';
  }

  void _resetFolders() {
    _folder = 0;
    _folderPath = '/';
    _spaceFolder = 0;
  }

  void _setBrowseFolder(int folder) {
    _folder = folder;
    _folderPath = _activeIndex?.pathOf(folder) ?? '/';
  }

  void _setPinnedPaths(Object scope, List<String> paths) {
    if (!mounted || _closing || scope != _locationScope) return;
    if (_pinnedScope == scope && listEquals(_pinnedPaths, paths)) return;
    setState(() {
      _pinnedScope = scope;
      _pinnedPaths = paths;
    });
  }

  void _openPinnedPath(String path) {
    final index = _activeIndex;
    final target = index?.idOfPath(path);
    if (target == null ||
        (target != 0 && index!.entries[target]?.isDirectory != true)) {
      _showMessage('当前索引中找不到此固定目录。');
      return;
    }
    setState(() {
      _workspace = 1;
      _requestedPinnedSource = _source;
      _requestedPinnedPath = path;
      _pinnedPathRequest++;
    });
  }

  void _choose(String value) {
    setState(() {
      _serial = value;
      _manualSerial = value;
      _holdAutoConnect = false;
      _online = false;
      _detail = null;
    });
    _syncRequested = true;
    unawaited(_cycle(forceDiscovery: true));
  }

  void _toggleSync() {
    setState(() {
      _holdAutoConnect = !_holdAutoConnect;
      if (_holdAutoConnect) _online = false;
    });
    _syncRequested = true;
    unawaited(_cycle(forceDiscovery: true));
  }

  Future<void> _chooseAdb() async {
    final file = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(label: 'ADB 程序', extensions: ['exe']),
      ],
      confirmButtonText: '使用此程序',
    );
    if (!mounted || file == null || _reading || _closing || _switchingAdb) {
      return;
    }
    if (file.name.toLowerCase() != 'adb.exe') {
      setState(() => _detail = '请选择 Android Platform Tools 中的 adb.exe。');
      return;
    }
    _switchingAdb = true;
    _timer?.cancel();
    _discoveryTimer?.cancel();
    setState(() => _reading = true);
    try {
      await _sync.close();
      if (!mounted || _closing) return;
      _adb = DesktopAdb(executable: file.path);
      _sync = DesktopSync(_adb);
      setState(() {
        _devices = [];
        _serial = null;
        _manualSerial = null;
        _online = false;
        _holdAutoConnect = false;
      });
    } finally {
      _switchingAdb = false;
      if (mounted && !_closing) {
        setState(() => _reading = false);
        unawaited(_cycle(forceDiscovery: true));
      }
    }
  }

  void _showFolder(int folder, {required int workspace}) {
    setState(() {
      _workspace = workspace;
      if (workspace == 0) {
        _spaceFolder = folder;
      } else {
        _setBrowseFolder(folder);
      }
    });
  }

  Future<void> _openSnapshot(String path) async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final data = await _store.open(path);
      if (!mounted) return;
      setState(() {
        _snapshot = data;
        _workspace = 0;
        _detail = null;
        _resetFolders();
      });
    } catch (error) {
      if (mounted) _showMessage('无法打开快照：${_brief(error)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _importSnapshot() async {
    if (_saving) return;
    final chosen = await openFile(
      acceptedTypeGroups: const [
        XTypeGroup(
          label: 'ViewFile 快照',
          extensions: ['vfsnapshot', 'vfsnap', 'json', 'gz'],
        ),
      ],
      confirmButtonText: '导入',
    );
    if (chosen == null || !mounted || _saving) return;
    setState(() => _saving = true);
    try {
      await _store.importFile(chosen.path);
      await _loadHistory();
      if (mounted) _showMessage('快照已导入。');
    } catch (error) {
      if (mounted) _showMessage('无法导入快照：${_brief(error)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _showLive() {
    setState(() {
      _snapshot = null;
      _workspace = 0;
      _resetFolders();
    });
  }

  Future<void> _saveSnapshot() async {
    final index = _liveIndex;
    final device = _indexedDevice;
    if (index == null || device == null || _saving) return;
    var name = '';
    final chosen = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('保存设备快照'),
        content: SizedBox(
          width: 390,
          child: TextField(
            decoration: InputDecoration(
              labelText: '快照名称',
              hintText: device.model,
            ),
            autofocus: true,
            onChanged: (text) => name = text,
            onSubmitted: (text) => Navigator.pop(context, text.trim()),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, name.trim()),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (!mounted || chosen == null) return;
    if (!identical(index, _liveIndex) ||
        _indexedDevice?.serial != device.serial) {
      _showMessage('设备数据已切换，请重新保存快照。');
      return;
    }
    setState(() => _saving = true);
    try {
      await _store.save(index, device, name: chosen.isEmpty ? null : chosen);
      await _loadHistory();
      if (mounted) _showMessage('快照已保存到本机。');
    } catch (error) {
      if (mounted) _showMessage('无法保存快照：${_brief(error)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _showMessage(String text) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  DesktopSnapshot? _currentForCompare() {
    final index = _liveIndex;
    final device = _indexedDevice;
    if (index == null || device == null) return null;
    return DesktopSnapshot(
      DesktopSnapshotSummary(
        path: '@live',
        name: '${device.model} ${_online ? '实时索引' : '上次同步索引'}',
        serial: device.serial,
        model: device.model,
        created: _lastUpdate ?? DateTime.now(),
        entries: index.length,
        bytes: 0,
      ),
      index,
    );
  }

  Future<void> _openQuickActions() async {
    if (_closing || _showingQuickActions) return;
    _showingQuickActions = true;
    QuickAction? selected;
    try {
      selected = await showDialog<QuickAction>(
        context: context,
        builder: (context) => QuickActionsDialog(
          actions: [
            for (final (workspace, icon, _, label) in _areas)
              QuickAction(
                label,
                icon,
                () => setState(() => _workspace = workspace),
                keywords: switch (workspace) {
                  0 => '大小 占用 矩形图 space',
                  1 => '查找 浏览 文件夹 search',
                  _ => '历史 比较 snapshot',
                },
              ),
            QuickAction(
              '刷新设备与索引',
              Icons.refresh,
              () => unawaited(_cycle(forceDiscovery: true)),
              keywords: '重新连接 USB refresh',
            ),
            if (_liveIndex != null && !_saving)
              QuickAction(
                '保存实时索引为快照',
                Icons.save_outlined,
                () => unawaited(_saveSnapshot()),
                keywords: '备份 snapshot save',
              ),
            QuickAction(
              '导入快照',
              Icons.file_open_outlined,
              () => unawaited(_importSnapshot()),
              keywords: '打开 vfsnap import',
            ),
            if (_activeSnapshot != null && _liveIndex != null)
              QuickAction(
                '返回实时索引',
                Icons.sensors,
                _showLive,
                keywords: '在线 live',
              ),
            for (final (mode, icon, label, keywords) in const [
              (
                ThemeMode.system,
                Icons.brightness_auto_outlined,
                '外观跟随系统',
                'system',
              ),
              (ThemeMode.light, Icons.light_mode_outlined, '切换浅色外观', 'light'),
              (ThemeMode.dark, Icons.dark_mode_outlined, '切换深色外观', '夜间 dark'),
            ])
              if (mode != widget.appearance)
                QuickAction(
                  label,
                  icon,
                  () => unawaited(widget.onAppearance(mode)),
                  keywords: '主题 $keywords',
                ),
          ],
        ),
      );
    } finally {
      _showingQuickActions = false;
    }
    if (mounted && !_closing) selected?.run();
  }

  @override
  Widget build(BuildContext context) {
    final p = WorkspaceColors.of(context);
    final activeSnapshot = _activeSnapshot;
    final active = _activeIndex;
    final activeView = _workspace;
    final revision = active?.contentRevision ?? 0;
    final locationScope = _locationScope;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            unawaited(_openQuickActions()),
        if (activeView == 1 && active != null)
          ...FileWorkspaceState.navigationShortcuts(
            () => _fileWorkspace.currentState,
          ),
      },
      child: Focus(
        autofocus: true,
        skipTraversal: true,
        child: Scaffold(
          body: SafeArea(
            child: LayoutBuilder(
              builder: (context, limits) {
                final canExpand = limits.maxWidth >= 720;
                final compact =
                    !canExpand || (_compactSidebar ?? limits.maxWidth < 900);
                final horizontalInset = limits.maxWidth >= 1100 ? 24.0 : 14.0;
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _sidebar(p, compact),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _toolbar(p, activeSnapshot, compact, canExpand),
                          if (_detail != null && !_online)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                                vertical: 6,
                              ),
                              color: p.warningSurface,
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.info_outline,
                                    size: 15,
                                    color: p.warning,
                                  ),
                                  const SizedBox(width: 7),
                                  Expanded(
                                    child: Text(
                                      _detail!,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: p.warning,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    tooltip: '关闭提示',
                                    onPressed: () =>
                                        setState(() => _detail = null),
                                    icon: Icon(
                                      Icons.close,
                                      size: 15,
                                      color: p.warning,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          Expanded(
                            child: Padding(
                              padding: EdgeInsets.fromLTRB(
                                horizontalInset,
                                16,
                                horizontalInset,
                                14,
                              ),
                              child: IndexedStack(
                                index: activeView,
                                sizing: StackFit.expand,
                                children: [
                                  TickerMode(
                                    enabled: activeView == 0,
                                    child: active == null
                                        ? _noData()
                                        : SpaceWorkspace(
                                            index: active,
                                            epoch: _source,
                                            revision: revision,
                                            initialFolder: _spaceFolder,
                                            enabled: activeView == 0,
                                            onBrowse: (folder) => _showFolder(
                                              folder,
                                              workspace: 1,
                                            ),
                                          ),
                                  ),
                                  TickerMode(
                                    enabled: activeView == 1,
                                    child: active == null
                                        ? _noData()
                                        : FileWorkspace(
                                            key: _fileWorkspace,
                                            index: active,
                                            source: _source,
                                            revision: revision,
                                            folder: _folder,
                                            adb: _adb,
                                            device: _entryActions,
                                            locationSerial: _locationSerial,
                                            onPinnedPathsChanged: (paths) =>
                                                _setPinnedPaths(
                                                  locationScope,
                                                  paths,
                                                ),
                                            requestedPinnedPath:
                                                _requestedPinnedSource ==
                                                    _source
                                                ? _requestedPinnedPath
                                                : null,
                                            pinnedPathRequest:
                                                _pinnedPathRequest,
                                            store: _store,
                                            enabled: activeView == 1,
                                            onFolderChanged: (folder) =>
                                                setState(
                                                  () =>
                                                      _setBrowseFolder(folder),
                                                ),
                                            onSpace: (folder) => _showFolder(
                                              folder,
                                              workspace: 0,
                                            ),
                                            onChanged: () =>
                                                unawaited(_cycle()),
                                          ),
                                  ),
                                  TickerMode(
                                    enabled: activeView == 2,
                                    child: SnapshotWorkspace(
                                      history: _history,
                                      live: _currentForCompare(),
                                      activePath: activeSnapshot?.summary.path,
                                      loading: _saving,
                                      onOpen: _openSnapshot,
                                      onSave: _liveIndex == null
                                          ? null
                                          : _saveSnapshot,
                                      onImport: _importSnapshot,
                                      onLive: _liveIndex == null
                                          ? null
                                          : _showLive,
                                      openSnapshot: _store.open,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          _footer(p, activeSnapshot, active),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _noData() {
    final p = WorkspaceColors.of(context);
    final device = _chosen;
    final busy =
        device?.ready == true &&
        !_holdAutoConnect &&
        (_reading || _sync.device != null);
    final (title, description) = switch (device?.state) {
      'unauthorized' => ('请在手机授权 USB 调试', '解锁手机并允许 USB 调试，授权后会自动连接。'),
      'offline' => ('手机离线', '检查手机的 USB 连接，设备就绪后会自动连接。'),
      _ when busy => ('正在等待手机索引', '首次同步可能需要一些时间。'),
      _ when device == null && _devices.length > 1 => (
        '请选择设备',
        '在侧栏的设备连接菜单中选择要同步的手机。',
      ),
      _ => ('连接 Android 手机', '连接 USB 并在手机上授权调试，或打开本机快照。'),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.surface,
        border: Border.all(color: p.line),
        borderRadius: BorderRadius.circular(8),
      ),
      child: BlankState(
        icon: Icons.usb_rounded,
        title: title,
        detail: description,
        action: busy
            ? const SizedBox(
                width: 100,
                child: LinearProgressIndicator(minHeight: 2),
              )
            : FilledButton.icon(
                onPressed: () => _cycle(forceDiscovery: true),
                icon: const Icon(Icons.usb, size: 16),
                label: const Text('检测设备'),
              ),
      ),
    );
  }

  static const _areas = [
    (1, Icons.search_rounded, Icons.search_rounded, '文件搜索'),
    (0, Icons.bar_chart_outlined, Icons.bar_chart_rounded, '空间分析'),
    (2, Icons.layers_outlined, Icons.layers_outlined, '快照对比'),
  ];

  Widget _sidebar(WorkspaceColors p, bool compact) {
    final device = _chosen;
    final paths = _activeIndex != null && _pinnedScope == _locationScope
        ? _pinnedPaths
        : const <String>[];
    return Container(
      key: const ValueKey('workspace-sidebar'),
      width: compact ? 62 : 208,
      decoration: BoxDecoration(
        color: p.rail,
        border: Border(right: BorderSide(color: p.line)),
      ),
      padding: EdgeInsets.fromLTRB(compact ? 8 : 12, 12, compact ? 8 : 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 33,
            child: Row(
              mainAxisAlignment: compact
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                SizedBox(
                  width: compact ? 28 : 35,
                  child: Align(
                    alignment: compact
                        ? Alignment.center
                        : Alignment.centerRight,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: p.teal,
                        borderRadius: const BorderRadius.only(
                          topLeft: Radius.circular(7),
                          topRight: Radius.circular(7),
                          bottomRight: Radius.circular(7),
                          bottomLeft: Radius.circular(3),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(5),
                        child: Icon(
                          Icons.folder_open_outlined,
                          size: 17,
                          color: p.scheme.onPrimary,
                        ),
                      ),
                    ),
                  ),
                ),
                if (!compact) ...[
                  const SizedBox(width: 9),
                  Text(
                    'ViewFile',
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 20),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.only(bottom: 4),
              children: [
                if (!compact) _sidebarLabel(p, '工作区'),
                for (final (area, normal, selected, label) in _areas)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: _WorkspaceNavigationItem(
                      key: ValueKey('workspace-$area'),
                      label: label,
                      icon: _workspace == area ? selected : normal,
                      compact: compact,
                      selected: _workspace == area,
                      onPressed: () => setState(() => _workspace = area),
                    ),
                  ),
                if (paths.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  if (!compact) _sidebarLabel(p, '固定目录'),
                  for (final path in paths)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 3),
                      child: _WorkspaceNavigationItem(
                        key: ValueKey('pinned-location:$path'),
                        label: path == '/' ? '设备' : path.split('/').last,
                        tooltip: path,
                        icon: Icons.folder_outlined,
                        compact: compact,
                        selected: _workspace == 1 && _folderPath == path,
                        subdued: true,
                        onPressed: () => _openPinnedPath(path),
                      ),
                    ),
                ],
              ],
            ),
          ),
          Divider(height: 12, color: p.line, thickness: 1),
          PopupMenuButton<String>(
            tooltip: '设备连接',
            position: PopupMenuPosition.over,
            onSelected: (value) {
              switch (value) {
                case '@adb':
                  unawaited(_chooseAdb());
                case '@refresh':
                  unawaited(_cycle(forceDiscovery: true));
                case '@toggle':
                  _toggleSync();
                default:
                  _choose(value);
              }
            },
            itemBuilder: (context) => [
              for (final row in _devices)
                CheckedPopupMenuItem(
                  checked: row.serial == _serial,
                  value: row.serial,
                  child: Text('${row.model} (${row.serial})'),
                ),
              if (_devices.isNotEmpty) const PopupMenuDivider(),
              const PopupMenuItem(value: '@refresh', child: Text('检测设备')),
              PopupMenuItem(
                value: '@toggle',
                child: Text(_holdAutoConnect ? '继续同步' : '暂停同步'),
              ),
              const PopupMenuItem(value: '@adb', child: Text('选择 adb.exe')),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                children: [
                  SizedBox(
                    width: compact ? 44 : 33,
                    child: Center(
                      child: Icon(
                        Icons.phone_android_rounded,
                        size: 19,
                        color: p.secondary,
                      ),
                    ),
                  ),
                  if (!compact) ...[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            device?.model ??
                                _activeSnapshot?.summary.model ??
                                '设备连接',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: p.ink,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Row(
                            children: [
                              if (_online) ...[
                                _statusDot(p.success),
                                const SizedBox(width: 5),
                              ],
                              Expanded(
                                child: Text(
                                  _health,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: p.secondary,
                                    fontSize: 11,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    Icon(Icons.unfold_more, color: p.secondary, size: 15),
                  ],
                ],
              ),
            ),
          ),
          PopupMenuButton<ThemeMode>(
            tooltip: '外观',
            onSelected: (mode) => unawaited(widget.onAppearance(mode)),
            itemBuilder: (context) => [
              for (final (mode, title) in [
                (ThemeMode.system, '跟随系统'),
                (ThemeMode.light, '浅色'),
                (ThemeMode.dark, '深色'),
              ])
                CheckedPopupMenuItem(
                  checked: mode == widget.appearance,
                  value: mode,
                  child: Text(title),
                ),
            ],
            child: SizedBox(
              height: 32,
              child: Row(
                children: [
                  SizedBox(
                    width: compact ? 44 : 33,
                    child: Icon(
                      p.dark
                          ? Icons.dark_mode_outlined
                          : Icons.light_mode_outlined,
                      size: 17,
                      color: p.secondary,
                    ),
                  ),
                  if (!compact)
                    Expanded(
                      child: Text(
                        '外观',
                        style: TextStyle(color: p.secondary, fontSize: 12),
                      ),
                    ),
                  if (!compact)
                    Icon(Icons.more_horiz, size: 16, color: p.secondary),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sidebarLabel(WorkspaceColors p, String text) => Padding(
    padding: const EdgeInsets.fromLTRB(8, 0, 8, 7),
    child: Text(text, style: TextStyle(color: p.secondary, fontSize: 11)),
  );

  Widget _statusDot(Color color) => DecoratedBox(
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    child: const SizedBox(width: 6, height: 6),
  );

  Widget _toolbar(
    WorkspaceColors p,
    DesktopSnapshot? snapshot,
    bool compact,
    bool canExpand,
  ) {
    final source =
        snapshot?.summary.name ?? _indexedDevice?.model ?? _chosen?.model;
    return Container(
      height: 52,
      padding: EdgeInsets.symmetric(horizontal: canExpand ? 16 : 8),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: p.line)),
      ),
      child: Row(
        children: [
          if (canExpand) ...[
            IconButton(
              tooltip: compact ? '展开侧栏' : '折叠侧栏',
              onPressed: () => setState(() => _compactSidebar = !compact),
              icon: const Icon(Icons.view_sidebar_outlined, size: 18),
            ),
            const SizedBox(width: 6),
          ],
          Icon(
            snapshot == null
                ? Icons.phone_android_outlined
                : Icons.layers_outlined,
            color: p.secondary,
            size: 15,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Tooltip(
              message: source ?? 'Android 设备',
              child: Text(
                source ?? 'Android 设备',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: p.secondary, fontSize: 12),
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (canExpand) ...[
            TextButton.icon(
              onPressed: () => unawaited(_cycle(forceDiscovery: true)),
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('刷新'),
            ),
            const SizedBox(width: 6),
            Tooltip(
              message: '快捷操作（Ctrl+K）',
              child: OutlinedButton.icon(
                style: OutlinedButton.styleFrom(foregroundColor: p.secondary),
                onPressed: () => unawaited(_openQuickActions()),
                icon: const Icon(Icons.keyboard_command_key, size: 15),
                label: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('快捷操作'),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 1,
                      ),
                      decoration: BoxDecoration(
                        border: Border.all(color: p.line),
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: const Text(
                        'Ctrl K',
                        style: TextStyle(fontSize: 10),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ] else ...[
            IconButton(
              onPressed: () => unawaited(_cycle(forceDiscovery: true)),
              icon: const Icon(Icons.refresh, size: 17),
              tooltip: '刷新',
            ),
            IconButton(
              onPressed: () => unawaited(_openQuickActions()),
              icon: const Icon(Icons.keyboard_command_key, size: 17),
              tooltip: '快捷操作（Ctrl+K）',
            ),
          ],
        ],
      ),
    );
  }

  Widget _footer(
    WorkspaceColors p,
    DesktopSnapshot? snapshot,
    DesktopIndex? index,
  ) {
    final status = snapshot != null
        ? '离线快照'
        : _online
        ? '实时索引'
        : _liveIndex != null
        ? '上次同步的索引'
        : '等待设备';
    final time = snapshot?.summary.created ?? _lastUpdate;
    return Container(
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: p.background,
        border: Border(top: BorderSide(color: p.line)),
      ),
      child: Row(
        children: [
          _statusDot(_online && snapshot == null ? p.success : p.secondary),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              status,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: p.secondary, fontSize: 11),
            ),
          ),
          if (index != null)
            Text(
              '${countLabel(index.length)} 项索引',
              style: metricStyle.copyWith(color: p.secondary, fontSize: 11),
            ),
          if (index != null && time != null) const SizedBox(width: 12),
          if (time != null)
            Text(
              timeLabel(time),
              style: metricStyle.copyWith(color: p.secondary, fontSize: 11),
            ),
        ],
      ),
    );
  }
}

class _WorkspaceNavigationItem extends StatelessWidget {
  const _WorkspaceNavigationItem({
    super.key,
    required this.label,
    required this.icon,
    required this.compact,
    required this.selected,
    required this.onPressed,
    this.tooltip,
    this.subdued = false,
  });

  final String label;
  final IconData icon;
  final bool compact;
  final bool selected;
  final bool subdued;
  final String? tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final p = WorkspaceColors.of(context);
    final highlighted = selected && !subdued;
    final foreground = highlighted ? p.scheme.onSecondaryContainer : p.ink;
    return Tooltip(
      message: tooltip ?? label,
      excludeFromSemantics: true,
      child: Semantics(
        label: compact ? label : null,
        selected: selected,
        child: SizedBox(
          height: 34,
          child: TextButton(
            onPressed: onPressed,
            style:
                TextButton.styleFrom(
                  alignment: compact ? Alignment.center : Alignment.centerLeft,
                  padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 8),
                  backgroundColor: highlighted
                      ? p.selection
                      : selected
                      ? p.hover
                      : null,
                  foregroundColor: foreground,
                  textStyle: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ).copyWith(
                  side: WidgetStateProperty.resolveWith(
                    (states) => BorderSide(
                      color: states.contains(WidgetState.focused)
                          ? p.teal
                          : Colors.transparent,
                    ),
                  ),
                ),
            child: Row(
              mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
              children: [
                Icon(
                  icon,
                  color: highlighted ? foreground : p.secondary,
                  size: 17,
                ),
                if (!compact) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
