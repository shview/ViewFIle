import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'core/adb_privilege.dart';
import 'core/desktop_control.dart';
import 'core/diagnostic_log.dart';
import 'core/relay_shell.dart';
import 'core/viewfile_core.dart';
import 'core/window_chrome.dart';
import 'ui/design.dart';
import 'ui/kit.dart';
import 'ui/file_workspace.dart';
import 'ui/quick_actions.dart';
import 'ui/settings_page.dart';
import 'ui/snapshot_workspace.dart';
import 'ui/space_workspace.dart';

void main(List<String> arguments) {
  DesktopLog.initFromEnvironment();
  runApp(ViewFileApp(controlEnabled: arguments.contains('--mcp')));
}

class ViewFileApp extends StatefulWidget {
  /// 测试用开关：置 true 时不读也不写「上次设备」（避免本机文件影响「多台设备要选」的用例）。
  static bool lastDeviceMemoryDisabled = false;

  /// 测试用开关：置 true 时不查设备友好名（会起一次带超时的 adb 调用，测试里会留下待定计时器）。
  static bool deviceLabelsDisabled = false;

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
      // Above the navigator, so dialogs can post messages too.
      builder: (context, child) =>
          VfToastHost(child: child ?? const SizedBox.shrink()),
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
  bool _disconnecting = false;
  Timer? _discoveryTimer;
  Future<void>? _discovery;
  bool _discoveryRequested = false;
  bool _syncRequested = false;
  bool _switchingAdb = false;

  /// 「ADB 授权」通道（桌面端用 adb 拉起的 shell 守护进程）的最近一次探测结果。
  AdbPrivilegeStatus? _adbPrivilege;
  String? _adbPrivilegeSerial;
  bool _adbPrivilegePending = false;
  List<DesktopDevice> _devices = [];
  List<DesktopSnapshotSummary> _history = [];
  String? _serial;
  /// db devices 报的是代号时用它显示友好名（例如 22041211AC -> Redmi K50）。
  final Map<String, String> _deviceLabels = {};

  String? _manualSerial;

  /// 上次用过的设备（写进本机设置目录）。多台同时连着时用它决定默认接哪台。
  String? _rememberedSerial = _readRememberedSerial();

  static String? _rememberedSerialPath() {
    final base = Platform.environment['LOCALAPPDATA'] ??
        Platform.environment['HOME'];
    return base == null ? null : '$base\\ViewFile Desktop\\last-device.txt';
  }

  static String? _readRememberedSerial() {
    if (ViewFileApp.lastDeviceMemoryDisabled) return null;
    final path = _rememberedSerialPath();
    if (path == null) return null;
    try {
      final text = File(path).readAsStringSync().trim();
      return text.isEmpty ? null : text;
    } catch (_) {
      return null;
    }
  }

  /// Resolve the friendly display name once per ready device (cheap props query).
  void _resolveDeviceLabel(DesktopDevice device) {
    if (ViewFileApp.deviceLabelsDisabled) return;
    if (_deviceLabels.containsKey(device.serial)) return;
    unawaited(
      _adb.friendlyName(device).then((value) {
        if (!mounted || _closing || value.isEmpty) return;
        if (_deviceLabels[device.serial] == value) return;
        setState(() => _deviceLabels[device.serial] = value);
      }),
    );
  }
  void _rememberSerial(String serial) {
    if (ViewFileApp.lastDeviceMemoryDisabled) return;
    if (serial == _rememberedSerial) return;
    final path = _rememberedSerialPath();
    if (path == null) return;
    try {
      final file = File(path);
      file.parent.createSync(recursive: true);
      file.writeAsStringSync('$serial\n');
      _rememberedSerial = serial;
      DesktopLog.info('remembered device $serial');
    } catch (_) {
      // 记不住就退回「每次问你要选哪台」，不影响连接。
    }
  }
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

  /// 正在读的那份快照。用户换快照、回到实时索引或关窗口时用它取消读取。
  SnapshotCancellation? _snapshotCancellation;
  bool _online = false;

  /// 诊断日志当前是否在写（来源是设置页里的开关）。
  /// 初始值取进程启动时 `VIEWFILE_LOG` 的效果，避免「其实在写日志、页面却显示关」。
  bool _logToFile = DesktopLog.enabled;
  bool _holdAutoConnect = false;
  bool _showingQuickActions = false;
  bool? _compactSidebar;

  /// 窗口当前是否最大化。标题条上的按钮图标跟着它换，来源是原生 runner
  /// 在 WM_SIZE 时推过来的 `stateChanged`。
  bool _maximized = false;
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
    WindowChrome.setStateListener(_onWindowStateChanged);
    unawaited(_readWindowState());
    // 控制桥现在总是开：手机侧的「桌面中转」要 adb reverse 到它上面执行只读命令
    // （应用自己连不上 shell 进程）。测试进程里不起，免得绑端口、写真实状态文件。
    final wantBridge =
        widget.controlEnabled || Platform.environment['FLUTTER_TEST'] != 'true';
    if (wantBridge) {
      _control =
          DesktopControlServer.start(
            settingsDirectory: _store.settingsDirectory,
            run: _runControlAction,
          ).then<DesktopControlServer?>(
            (server) {
              // 中转端口与令牌交给同步层：连上设备后由它负责 adb reverse。
              _sync.relayTargetPort = server.port;
              _sync.relayToken = server.token;
              DesktopLog.info('relay bridge on ${server.port}');
              return server;
            },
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
    _snapshotCancellation?.cancel();
    WindowChrome.setStateListener(null);
    _lifecycle.dispose();
    unawaited(_shutDown());
    super.dispose();
  }

  void _onWindowStateChanged(bool maximized) {
    if (!mounted || _maximized == maximized) return;
    setState(() => _maximized = maximized);
  }

  /// 启动时问一次当前状态：窗口可能是从命令行最大化打开的。
  Future<void> _readWindowState() async {
    final maximized = await WindowChrome.isMaximized();
    if (mounted) _onWindowStateChanged(maximized);
  }

  Future<AppExitResponse> _onExitRequested() async {
    // Transfers and exports leave half-written files behind when cut off.
    if (mounted && DesktopActivity.instance.isActive) {
      final leave = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('仍有操作进行中'),
          content: const Text('文件传输或导出还没有结束，现在退出会在手机或电脑上留下未完成的临时文件。仍要退出吗？'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('继续等待'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: WorkspaceColors.of(context).danger,
              ),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('仍然退出'),
            ),
          ],
        ),
      );
      if (leave != true) return AppExitResponse.cancel;
    }
    // An adb that no longer answers must not keep the window open until its
    // timeout runs out: say what is happening, wait briefly, then let go.
    if (mounted) {
      setState(() {
        _disconnecting = true;
        _online = false;
        _detail = null;
        _health = '正在断开连接…';
      });
    }
    try {
      await _within(
        Future.wait([_shutDown(), WidgetsBinding.instance.endOfFrame]),
        _shutdownGrace,
      );
    } catch (error) {
      debugPrint('ViewFile shutdown cleanup failed: $error');
    }
    DesktopAdb.terminateAll();
    return AppExitResponse.exit;
  }

  static const _shutdownGrace = Duration(seconds: 2);

  /// Waits for [work], but no longer than [limit].
  static Future<void> _within(Future<void> work, Duration limit) async {
    final expired = Completer<void>();
    final timer = Timer(limit, expired.complete);
    try {
      await Future.any([work, expired.future]);
    } finally {
      timer.cancel();
    }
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
        // A transfer cut short removes its own temporary files.
        DesktopAdb.cancelTransfers(),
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
      case 'phoneSettings':
        // 读手机端设置快照（与设置页走同一个 companion 通道），把条目数与特权层级
        // 一起带回来，便于脚本化验收「ADB 授权是否真的生效」。
        return _sync.requestSettings();
      case 'shell':
        // 桌面中转：手机上发来的**只读**命令，在这里用 adb shell 执行后回传。
        final command = stringArgument('command', allowEmpty: true);
        final device = _chosen;
        if (device == null || !device.ready) {
          throw StateError('手机没有连接。');
        }
        return RelayShellRunner(_adb).run(device, command);
      case 'rebuildIndex':
        await _sync.requestRebuild();
        return {'started': true};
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
    // 多台同时连着时，默认接上次用过的那台：来回拔插/换机不用每次在菜单里点。
    final remembered = _rememberedSerial == null
        ? null
        : next
              .where((device) => device.serial == _rememberedSerial && device.ready)
              .firstOrNull;
    final selected =
        retained != null && (retained.ready || retained.serial == _manualSerial)
        ? retained
        : ready.length == 1
        ? ready.single
        : remembered ?? retained ?? (next.length == 1 ? next.single : null);
    DesktopLog.info(
      'devices: count=${next.length} ready=${ready.length} '
      'remembered=$_rememberedSerial selected=${selected?.serial}',
    );
    if (selected != null && selected.ready) {
      _rememberSerial(selected.serial);
      _resolveDeviceLabel(selected);
    }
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
      if (online && !_adbPrivilegePending && _adbPrivilegeSerial != target.serial) {
        // 每次连上（或换了设备）探一次「ADB 授权」通道：没有 root、也没装 Shizuku 的手机靠它。
        _adbPrivilegePending = true;
        final probeTarget = target;
        unawaited(() async {
          final status = await AdbPrivilege.ensure(adb: _adb, device: probeTarget);
          DesktopLog.info('ADB privilege for ${probeTarget.serial}: ${status.label}');
          if (mounted) {
            setState(() {
              _adbPrivilege = status;
              _adbPrivilegeSerial = probeTarget.serial;
            });
          }
          _adbPrivilegePending = false;
        }());
      }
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
          _releaseFallback();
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
    if (!mounted || file == null || _closing || _switchingAdb) return;
    // A sync cycle is in flight most of the time while a phone is connected;
    // wait for it to finish rather than drop the choice.
    while (mounted && !_closing && !_switchingAdb && _reading) {
      await Future<void>.delayed(const Duration(milliseconds: 80));
    }
    if (!mounted || _closing || _switchingAdb) return;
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
    // 不再因为「正在读一份」就把这次点击丢掉：换快照时先把上一份作废，让用户
    // 不必等上一次读完。界面上的 loading 标记仍然只表示「有一份在读」。
    _snapshotCancellation?.cancel();
    final cancellation = SnapshotCancellation();
    _snapshotCancellation = cancellation;
    setState(() => _saving = true);
    try {
      final data = await _store.open(path, cancellation: cancellation);
      if (!mounted || cancellation.isCancelled) return;
      setState(() {
        _snapshot = data;
        _releaseFallback();
        _workspace = 0;
        _detail = null;
        _resetFolders();
      });
    } on SnapshotCancelledException {
      // 用户自己换掉了这次打开，不当作错误提示。
    } catch (error) {
      if (mounted && !cancellation.isCancelled) {
        _showMessage('无法打开快照：${_brief(error)}');
      }
    } finally {
      if (identical(_snapshotCancellation, cancellation)) {
        _snapshotCancellation = null;
      }
      if (mounted) setState(() => _saving = false);
    }
  }

  /// The startup fallback gives way to a live index or an opened snapshot, and
  /// nothing displays it after that: drop its tree and stop its search worker.
  void _releaseFallback() {
    final fallback = _cachedFallback;
    if (fallback == null) return;
    _cachedFallback = null;
    fallback.index.disposeSearch();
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
    if (chosen == null || !mounted) return;
    _snapshotCancellation?.cancel();
    final cancellation = SnapshotCancellation();
    _snapshotCancellation = cancellation;
    setState(() => _saving = true);
    try {
      await _store.importFile(chosen.path, cancellation: cancellation);
      if (!mounted || cancellation.isCancelled) return;
      await _loadHistory();
      if (mounted) _showMessage('快照已导入。');
    } on SnapshotCancelledException {
      // 窗口关掉了或用户换了操作：不提示。
    } catch (error) {
      if (mounted && !cancellation.isCancelled) {
        _showMessage('无法导入快照：${_brief(error)}');
      }
    } finally {
      if (identical(_snapshotCancellation, cancellation)) {
        _snapshotCancellation = null;
      }
      if (mounted) setState(() => _saving = false);
    }
  }

  void _showLive() {
    // 回到实时索引：正在读的快照没有必要读完了。
    _snapshotCancellation?.cancel();
    _snapshotCancellation = null;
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

  void _showMessage(String text) => VfToastHost.show(context, text);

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

  /// 侧栏底部的「设置」入口：外观切换上方那枚齿轮。
  Widget _settingsEntry(bool compact) => Center(
    child: VfIconButton(
      key: const ValueKey('sidebar-settings'),
      icon: Icons.settings_outlined,
      size: 36,
      tooltip: '设置',
      onPressed: () => unawaited(_openSettings()),
    ),
  );

  /// 打开设置页。页面本身不碰通道，这里只负责组装状态与回调。
  /// 手机随帧下发的只读状态（`SettingsPageState` 的字段来源）。
  Map<String, Object?>? get _phoneSettings => _sync.lastSettings;

  bool? _phoneBool(String key) => switch (_phoneSettings?[key]) {
    final bool value => value,
    _ => null,
  };

  String? _phoneString(String key) => switch (_phoneSettings?[key]) {
    final String value => value,
    _ => null,
  };

  /// 桌面端「重建索引」：只回「有没有开始」，完成与否由后续帧与状态栏体现。
  Future<void> _rebuildPhoneIndex() async {
    try {
      await _sync.requestRebuild();
      if (!mounted || _closing) return;
      setState(() {
        _health = '正在重建索引…';
        _detail = null;
      });
    } catch (error) {
      if (!mounted || _closing) return;
      setState(() {
        _health = '重建索引失败';
        _detail = _brief(error);
      });
    }
  }
  Future<void> _openSettings() async {
    if (_closing) return;
    // 打开设置页前向手机要一次完整快照：`SETTINGS` 走单独一条连接，不影响取帧；
    // 它比帧头多带 `tier`，所以每次打开都取一次（一次往返，通常十几毫秒）。
    if (_online && _sync.device != null) {
      try {
        await _sync.requestSettings();
      } catch (error) {
        DesktopLog.warn('settings request failed: ${_brief(error)}');
      }
      if (!mounted || _closing) return;
    }
    await showDialog<void>(
      context: context,
      barrierColor: const Color(0x66000000),
      builder: (context) => Center(
        child: SettingsPage(
          state: SettingsPageState(
            appearance: widget.appearance,
            logToFile: _logToFile,
            logPath: DesktopLog.defaultPath(),
            phoneConnected: _online,
            health: _health,
            entries: _activeIndex?.length ?? (_phoneSettings?['entries'] as int?),
            deepIndex: _phoneBool('deep'),
            systemPartitions: _phoneBool('system'),
            compactDatabase: _phoneBool('compact'),
            rootGranted: _phoneBool('root'),
            storageGranted: _phoneBool('storage'),
            watcherMode: _phoneString('watch'),
            privilegeTier: _phoneString('tier'),
            adbPrivilege: _adbPrivilege?.label,
          ),
          onAppearance: (mode) => unawaited(widget.onAppearance(mode)),
          onLogToFile: (value) {
            DesktopLog.setEnabled(value);
            if (mounted) setState(() => _logToFile = value);
          },
          onOpenLogDirectory: openLogDirectory,
          onSyncNow: () {
            Navigator.of(context).maybePop();
            unawaited(_cycle(forceDiscovery: true));
          },
          onRebuildIndex: () {
            Navigator.of(context).maybePop();
            unawaited(_rebuildPhoneIndex());
          },
        ),
      ),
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
    final c = WorkspaceColors.of(context);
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
        child: TitleBarSync(
          child: Material(
            type: MaterialType.canvas,
            color: c.background,
            child: LayoutBuilder(
              builder: (context, limits) {
                final canExpand = limits.maxWidth >= 720;
                final compact =
                    !canExpand || (_compactSidebar ?? limits.maxWidth < 900);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _captionBar(c, compact),
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _sidebar(c, compact, canExpand),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (_detail != null && !_online)
                                  _detailBanner(c),
                                Expanded(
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
                                                onBrowse: (folder) =>
                                                    _showFolder(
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
                                                      () => _setBrowseFolder(
                                                        folder,
                                                      ),
                                                    ),
                                                onSpace: (folder) =>
                                                    _showFolder(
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
                                          activePath:
                                              activeSnapshot?.summary.path,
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
                                _statusBar(c, activeSnapshot, active),
                              ],
                            ),
                          ),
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

  /// Explanation shown while there is no index to browse, live or saved.
  Widget _noData() {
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
    return BlankState(
      icon: Icons.usb_rounded,
      title: title,
      detail: description,
      action: busy
          ? const SizedBox(
              width: 120,
              child: LinearProgressIndicator(minHeight: 2),
            )
          : FilledButton.icon(
              onPressed: () => _cycle(forceDiscovery: true),
              icon: const Icon(Icons.usb, size: 15),
              label: const Text('检测设备'),
            ),
    );
  }

  static const _sidebarWidth = 224.0;
  static const _railWidth = 56.0;

  /// 自绘标题条的高度（逻辑像素）。必须与 `windows/runner/win32_window.cpp`
  /// 里的 `kCaptionHeightDips` 一致：那边按这个高度把顶部条带交给 HTCAPTION。
  static const _captionHeight = 40.0;

  /// 窗口按钮的宽度：3 × 46 = 138。同样必须与 `win32_window.cpp` 的
  /// `kCaptionButtonsWidthDips` 一致：那边把右侧这一块留成 HTCLIENT，
  /// 否则点击会被当成标题栏的拖动，按钮就按不动了。
  static const _captionButtonWidth = 46.0;
  static const _captionButtonsWidth = _captionButtonWidth * 3;

  static const _areas = [
    (1, Icons.search_rounded, Icons.search_rounded, '文件搜索'),
    (0, Icons.bar_chart_outlined, Icons.bar_chart_rounded, '空间分析'),
    (2, Icons.layers_outlined, Icons.layers_rounded, '快照对比'),
  ];

  static const _appearances = [
    (ThemeMode.system, Icons.brightness_auto_outlined, '外观：跟随系统'),
    (ThemeMode.light, Icons.light_mode_outlined, '外观：浅色'),
    (ThemeMode.dark, Icons.dark_mode_outlined, '外观：深色'),
  ];

  /// 自绘标题条：左侧与侧栏同宽同色，所以侧栏的颜色一路顶到窗口最上沿；
  /// 中间留空，拖动和双击最大化由系统按标题栏处理；右侧是三个窗口按钮。
  Widget _captionBar(WorkspaceColors c, bool compact) {
    final rail = compact ? _railWidth : _sidebarWidth;
    final line = Border(bottom: BorderSide(color: c.line));
    return Container(
      key: const ValueKey('window-caption'),
      height: _captionHeight,
      color: c.chrome,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: rail,
            padding: EdgeInsets.only(
              left: compact ? 0 : 14,
              right: compact ? 0 : 10,
            ),
            alignment: compact ? Alignment.center : Alignment.centerLeft,
            // 只在右边画分隔线：底部那条留给内容区，侧栏这边要连着往下走。
            decoration: BoxDecoration(
              border: Border(right: BorderSide(color: c.line)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const _AppMark(),
                if (!compact) ...[
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      'ViewFile',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: VfText.title(c.ink),
                    ),
                  ),
                ],
              ],
            ),
          ),
          // 空白拖动区。系统只在没最大化的窗口上把这条带子判成标题栏；最大化以后
          // 点击会作为普通客户区事件进到 Flutter，所以这里同时接手势：按下拖动交给
          // 原生起系统移动循环（Aero Snap 在那边），双击切换最大化 / 还原。
          Expanded(
            child: GestureDetector(
              key: const ValueKey('window-drag-area'),
              behavior: HitTestBehavior.opaque,
              // 只在最大化时接管：没最大化时窗口的标题条由系统按 HTCAPTION 处理
              // （拖动、Aero Snap 都是系统的），两边同时起移动循环会打架。
              onPanStart: (_) => _maximized
                  ? unawaited(WindowChrome.startDrag())
                  : null,
              onDoubleTap: _maximized
                  ? () => unawaited(WindowChrome.toggleMaximize())
                  : null,
              child: Container(decoration: BoxDecoration(border: line)),
            ),
          ),
          Container(
            width: _captionButtonsWidth,
            decoration: BoxDecoration(border: line),
            child: Row(
              children: [
                _CaptionButton(
                  tooltip: '最小化',
                  icon: Icons.remove_rounded,
                  iconSize: 13,
                  width: _captionButtonWidth,
                  onPressed: () => unawaited(WindowChrome.minimize()),
                ),
                _CaptionButton(
                  tooltip: _maximized ? '还原' : '最大化',
                  icon: _maximized ? Icons.filter_none : Icons.crop_square,
                  iconSize: _maximized ? 12 : 13,
                  width: _captionButtonWidth,
                  onPressed: () => unawaited(WindowChrome.toggleMaximize()),
                ),
                _CaptionButton(
                  tooltip: '关闭',
                  icon: Icons.close_rounded,
                  iconSize: 14,
                  width: _captionButtonWidth,
                  danger: true,
                  onPressed: () => unawaited(WindowChrome.close()),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _sidebar(WorkspaceColors c, bool compact, bool canExpand) {
    final paths = _activeIndex != null && _pinnedScope == _locationScope
        ? _pinnedPaths
        : const <String>[];
    return Container(
      key: const ValueKey('workspace-sidebar'),
      width: compact ? _railWidth : _sidebarWidth,
      decoration: BoxDecoration(
        color: c.chrome,
        border: Border(right: BorderSide(color: c.line)),
      ),
      padding: EdgeInsets.fromLTRB(8, compact ? 8 : 6, 8, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 应用标记和名称已经画在标题条左侧，这里只留折叠 / 展开这一个入口。
          if (canExpand)
            Align(
              alignment: compact ? Alignment.center : Alignment.centerRight,
              child: VfIconButton(
                icon: Icons.view_sidebar_outlined,
                size: 36,
                tooltip: compact ? '展开侧栏' : '折叠侧栏',
                onPressed: () => setState(() => _compactSidebar = !compact),
              ),
            ),
          SizedBox(height: compact ? 8 : 10),
          _quickActionsEntry(c, compact),
          const SizedBox(height: 8),
          Expanded(
            child: ListView(
              padding: EdgeInsets.zero,
              children: [
                if (!compact) const VfSectionLabel('工作区'),
                for (final (area, normal, selected, label) in _areas)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: VfNavItem(
                      key: ValueKey('workspace-$area'),
                      label: label,
                      icon: _workspace == area ? selected : normal,
                      compact: compact,
                      selected: _workspace == area,
                      onPressed: () => setState(() => _workspace = area),
                    ),
                  ),
                if (paths.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  if (!compact) const VfSectionLabel('固定目录'),
                  for (final path in paths)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: VfNavItem(
                        key: ValueKey('pinned-location:$path'),
                        label: path == '/' ? '设备' : path.split('/').last,
                        tooltip: path,
                        icon: Icons.folder_outlined,
                        compact: compact,
                        selected: _workspace == 1 && _folderPath == path,
                        onPressed: () => _openPinnedPath(path),
                      ),
                    ),
                ],
              ],
            ),
          ),
          _deviceFooter(c, compact),
          if (compact)
            Center(
              child: VfIconButton(
                icon: Icons.refresh,
                size: 36,
                tooltip: '刷新',
                onPressed: () => unawaited(_cycle(forceDiscovery: true)),
              ),
            ),
          const SizedBox(height: 8),
          _settingsEntry(compact),
          const SizedBox(height: 6),
          _appearanceControl(compact),
        ],
      ),
    );
  }

  /// Linear-style command entry at the top of the sidebar.
  Widget _quickActionsEntry(WorkspaceColors c, bool compact) => compact
      ? Center(
          child: VfIconButton(
            icon: Icons.keyboard_command_key,
            size: 36,
            tooltip: '快捷操作（Ctrl+K）',
            onPressed: () => unawaited(_openQuickActions()),
          ),
        )
      : TextButton(
          onPressed: () => unawaited(_openQuickActions()),
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 30),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            backgroundColor: c.sunken,
            foregroundColor: c.secondary,
            overlayColor: c.selection,
            textStyle: VfText.caption(c.secondary),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(6),
            ),
          ),
          child: Row(
            children: [
              Icon(Icons.keyboard_command_key, size: 15, color: c.tertiary),
              const SizedBox(width: 8),
              const Expanded(child: Text('快捷操作')),
              const VfKbd('Ctrl K'),
            ],
          ),
        );

  /// Device picker and sync state. The whole block opens the device menu.
  Widget _deviceFooter(WorkspaceColors c, bool compact) {
    final model = _chosen?.model ?? _activeSnapshot?.summary.model ?? '设备连接';
    void select(String value) {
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
    }

    // A quiet button cannot host an Expanded child, so the trigger is an
    // InkWell and the menu is attached directly.
    final trigger = MenuAnchor(
      alignmentOffset: const Offset(0, 4),
      menuChildren: [
        for (final row in _devices)
          VfMenuItem<String>(
            label: '${_deviceLabels[row.serial] ?? row.model} (${row.serial})',
            value: row.serial,
            selected: row.serial == _serial,
            autofocus: row.serial == _serial || _devices.first == row,
            onPressed: () => select(row.serial),
          ),
        if (_devices.isNotEmpty) const VfMenuDivider(),
        VfMenuItem<String>(
          autofocus: _devices.isEmpty,
          label: '检测设备',
          onPressed: () => select('@refresh'),
        ),
        VfMenuItem<String>(
          label: _holdAutoConnect ? '继续同步' : '暂停同步',
          onPressed: () => select('@toggle'),
        ),
        VfMenuItem<String>(
          label: '选择 adb.exe',
          onPressed: () => select('@adb'),
        ),
      ],
      builder: (context, controller, _) => Material(
        color: controller.isOpen ? c.hover : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          hoverColor: c.hover,
          onTap: controller.isOpen ? controller.close : controller.open,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 6),
            child: Row(
              children: [
                Icon(
                  Icons.phone_android_rounded,
                  size: 16,
                  color: _online ? c.success : c.secondary,
                ),
                if (!compact) ...[
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          model,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: VfText.caption(c.ink),
                        ),
                        const SizedBox(height: 1),
                        Row(
                          children: [
                            if (_online) ...[
                              VfStatusDot(c.success),
                              const SizedBox(width: 6),
                            ],
                            Expanded(
                              child: Text(
                                _health,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: VfText.micro(c.tertiary),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
    return Row(
      children: [
        Expanded(
          child: compact ? Tooltip(message: '设备连接', child: trigger) : trigger,
        ),
        if (!compact)
          VfIconButton(
            icon: Icons.refresh,
            tooltip: '刷新',
            onPressed: () => unawaited(_cycle(forceDiscovery: true)),
          ),
      ],
    );
  }

  Widget _appearanceControl(bool compact) {
    if (compact) {
      final current = _appearances.firstWhere(
        (item) => item.$1 == widget.appearance,
      );
      final next =
          _appearances[(_appearances.indexOf(current) + 1) %
              _appearances.length];
      return Center(
        child: VfIconButton(
          icon: current.$2,
          size: 36,
          tooltip: '${current.$3}，切换到${next.$3.substring(3)}',
          onPressed: () => unawaited(widget.onAppearance(next.$1)),
        ),
      );
    }
    return VfSegmented<ThemeMode>(
      value: widget.appearance,
      options: _appearances,
      onChanged: (mode) => unawaited(widget.onAppearance(mode)),
    );
  }

  /// Sync problem shown above the workspace while no device is online.
  Widget _detailBanner(WorkspaceColors c) => Container(
    key: const ValueKey('detail-banner'),
    padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
    decoration: BoxDecoration(
      color: c.warningSurface,
      border: Border(bottom: BorderSide(color: c.line)),
    ),
    child: Row(
      children: [
        Icon(Icons.info_outline, size: 15, color: c.warning),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            _detail!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: VfText.caption(c.warning),
          ),
        ),
        VfIconButton(
          icon: Icons.close,
          size: 24,
          iconSize: 14,
          tooltip: '关闭提示',
          onPressed: () => setState(() => _detail = null),
        ),
      ],
    ),
  );

  Widget _statusBar(
    WorkspaceColors c,
    DesktopSnapshot? snapshot,
    DesktopIndex? index,
  ) {
    final status = _disconnecting
        ? '正在断开连接…'
        : snapshot != null
        ? '离线快照'
        : _online
        ? '实时索引'
        : _liveIndex != null
        ? '上次同步的索引'
        : '等待设备';
    final time = snapshot?.summary.created ?? _lastUpdate;
    final source =
        snapshot?.summary.name ?? _indexedDevice?.model ?? _chosen?.model;
    return Container(
      height: 26,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: c.chrome,
        border: Border(top: BorderSide(color: c.line)),
      ),
      child: Row(
        children: [
          VfStatusDot(_online && snapshot == null ? c.success : c.tertiary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              source == null ? status : '$source · $status',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: VfText.caption(c.tertiary),
            ),
          ),
          if (index != null)
            Text(
              '${countLabel(index.length)} 项索引',
              style: VfText.caption(c.tertiary),
            ),
          if (index != null && time != null) const SizedBox(width: 12),
          if (time != null)
            Text(timeLabel(time), style: VfText.caption(c.tertiary)),
        ],
      ),
    );
  }
}

/// 22px app mark: a dark rounded square with a folder glyph.
class _AppMark extends StatelessWidget {
  const _AppMark();

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        color: c.interactive,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Icon(Icons.folder_open_rounded, size: 14, color: c.onInteractive),
    );
  }
}

/// 标题条上的一个窗口按钮：46 宽、撑满 40 高，悬停和按下各给一层反馈。
///
/// 关闭按钮悬停时用 danger 色填充，跟 Windows 自己的关窗按钮一个约定；
/// 其余两个用中性的 hover / selection，不引入 Material 的按钮外观。
class _CaptionButton extends StatefulWidget {
  const _CaptionButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    required this.width,
    this.iconSize = 13,
    this.danger = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;
  final double width;
  final double iconSize;
  final bool danger;

  @override
  State<_CaptionButton> createState() => _CaptionButtonState();
}

class _CaptionButtonState extends State<_CaptionButton> {
  bool _hovering = false;
  bool _pressing = false;

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    final Color background;
    final Color foreground;
    if (widget.danger) {
      background = _pressing
          ? Color.alphaBlend(const Color(0x22000000), c.danger)
          : _hovering
          ? c.danger
          : Colors.transparent;
      foreground = _hovering || _pressing ? c.onInverse : c.secondary;
    } else {
      background = _pressing
          ? c.selectionStrong
          : _hovering
          ? c.hover
          : Colors.transparent;
      foreground = _hovering ? c.ink : c.secondary;
    }
    return MouseRegion(
      cursor: SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() {
        _hovering = false;
        _pressing = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _pressing = true),
        onTapUp: (_) => setState(() => _pressing = false),
        onTapCancel: () => setState(() => _pressing = false),
        onTap: widget.onPressed,
        child: Tooltip(
          message: widget.tooltip,
          waitDuration: const Duration(milliseconds: 400),
          child: SizedBox(
            width: widget.width,
            height: double.infinity,
            child: Container(
              color: background,
              alignment: Alignment.center,
              child: Icon(
                widget.icon,
                size: widget.iconSize,
                color: foreground,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
