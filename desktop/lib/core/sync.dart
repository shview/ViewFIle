import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'adb.dart';
import 'index.dart';

/// 控制类命令的请求行（一行 JSON，带令牌与命令名）。
Map<String, Object?> controlRequestJson(String token, String command) => {
  'token': token,
  'command': command,
};

/// 手机端控制应答的校验：`ok` 为真的才返回，否则抛带原因的 [StateError]。
Map<String, Object?> decodeControlReply(Object? decoded) {
  if (decoded is! Map<String, Object?>) {
    throw const FormatException('手机端的控制应答格式有误。');
  }
  if (decoded['ok'] != true) {
    throw StateError(
      switch (decoded['error']) {
        final String value => value,
        _ => '手机端拒绝了这次操作。',
      },
    );
  }
  return decoded;
}

/// 帧头里的 `settings` 字段（手机随每个索引帧下发的只读状态）；没有就是 null。
Map<String, Object?>? settingsFromHead(Map<String, Object?> head) =>
    switch (head['settings']) {
      final Map<Object?, Object?> value => value.cast<String, Object?>(),
      _ => null,
    };
class DesktopUpdate {
  const DesktopUpdate(this.mode, this.index, this.message);
  final String mode;
  final DesktopIndex? index;
  final String message;
}

class DesktopSync {
  DesktopSync(this.adb);
  final DesktopAdb adb;
  DesktopDevice? _device;
  DesktopIndex? _index;
  String? _indexSerial;
  int? _port;
  String? _token;
  int _connection = 0;
  Map<String, Object?>? _settings;
  int _connectFailures = 0;
  bool _forceFull = false;
  DateTime? _lastRecovery;
  /// 桌面中转：手机回环端口要转发到本机的这个端口（控制桥），以及桥的令牌。
  int? relayTargetPort;
  String? relayToken;
  String? _relaySerial;
  String? relayError;
  bool get relayEstablished => _relaySerial != null;

  Future<DesktopUpdate>? _receive;
  Future<void>? _recovery;

  DesktopDevice? get device => _device;
  DesktopIndex? get index => _index;

  Future<void> attach(DesktopDevice device) async {
    final current = _device;
    if (current != null && current.sameTransport(device) && _port != null) {
      return;
    }
    final generation = ++_connection;
    await _clearConnection();
    if (generation != _connection) return;
    if (!device.ready) throw StateError('请在手机上授权 USB 调试。');
    final rng = Random.secure();
    final token = List.generate(
      16,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await adb.handOff(device, token);
    if (_connection != generation) return;
    final port = await adb.openPort(device);
    if (_connection != generation) {
      await _removePort(device, port);
      return;
    }
    if (_indexSerial != device.serial) {
      _index = null;
      _indexSerial = device.serial;
    }
    _device = device;
    _port = port;
    _token = token;
    await _ensureRelayReverse(device);
    // 连上就把中转端口/令牌下发给手机（不需要用户打开设置页）：手机侧缓存后
    // `PrivShell.tier()` 才会选到 RELAY。失败只记日志，不影响取索引。
    if (_relaySerial != null) {
      try {
        await requestSettings();
      } catch (error) {
        relayError = '下发中转参数失败：$error';
      }
    }
  }

  Future<DesktopUpdate> poll() {
    final port = _port;
    final token = _token;
    final connection = _connection;
    if (port == null || token == null) {
      return Future.value(DesktopUpdate('detached', _index, '手机连接已断开。'));
    }
    if (_receive case final active?) return active;
    final request = _fetch(port, token, connection);
    _receive = request;
    return request.whenComplete(() {
      if (_receive == request) _receive = null;
    });
  }

  Future<DesktopUpdate> _fetch(int port, String token, int generation) async {
    final requested = _index;
    try {
      final response = await _transferInIsolate(
        port,
        token,
        _forceFull ? null : requested?.epoch,
        _forceFull ? null : requested?.revision,
      );
      if (generation != _connection) {
        return DesktopUpdate('detached', _index, '手机连接已切换。');
      }
      _connectFailures = 0;
      if (response.settings != null) _settings = response.settings;
      switch (response.mode) {
        case 'full':
          _index = response.index!;
          _forceFull = false;
          return DesktopUpdate('full', _index, '手机索引已加载。');
        case 'delta':
          if (requested == null ||
              response.epoch != requested.epoch ||
              response.base != requested.revision) {
            _forceFull = true;
            throw const FormatException('增量基线与当前索引不一致。');
          }
          try {
            requested.apply(
              response.revision,
              response.count,
              response.changes!,
            );
          } on FormatException {
            _forceFull = true;
            rethrow;
          }
          return DesktopUpdate('delta', _index, '手机索引已同步。');
        case 'same':
          if (requested == null ||
              requested.epoch != response.epoch ||
              requested.revision != response.revision ||
              requested.length != response.count) {
            _forceFull = true;
            throw const FormatException('手机索引的版本与当前视图不一致。');
          }
          return DesktopUpdate('same', _index, '手机索引已同步。');
        case 'waiting':
          return DesktopUpdate(
            'waiting',
            _index,
            response.error ?? '等待手机完成索引。',
          );
        default:
          return DesktopUpdate('error', _index, response.error ?? '手机无法提供索引。');
      }
    } on SocketException {
      await _restoreLease(generation);
      return DesktopUpdate(
        'error',
        _index,
        '无法连接手机上的 ViewFile。请检查 USB 连接和手机端应用。',
      );
    } on TimeoutException {
      return DesktopUpdate('error', _index, '读取手机索引超时。');
    } on FormatException catch (error) {
      if (error.message == '手机端尚未开启索引共享。') await _restoreLease(generation);
      return DesktopUpdate('error', _index, error.message);
    } on IOException catch (error) {
      return DesktopUpdate('error', _index, '读取手机索引失败。$error');
    } on StateError catch (error) {
      return DesktopUpdate('error', _index, error.message);
    } catch (error) {
      // A gzip stream cut off mid-transfer, by an unplugged cable or a
      // killed phone app, fails with a native error none of the above match.
      return DesktopUpdate('error', _index, '读取手机索引失败。$error');
    }
  }

  Future<void> close() {
    _connection++;
    return _clearConnection();
  }

  Future<void> _restoreLease(int generation) async {
    final device = _device;
    final token = _token;
    final oldPort = _port;
    if (generation != _connection ||
        device == null ||
        token == null ||
        ++_connectFailures < 2) {
      return;
    }
    final previous = _lastRecovery;
    final now = DateTime.now();
    if (previous != null &&
        now.difference(previous) < const Duration(seconds: 15)) {
      return;
    }
    _lastRecovery = now;
    final recovery = Future<void>.microtask(() async {
      if (generation != _connection) return;
      try {
        await adb.handOff(device, token);
        if (generation != _connection) return;
        final port = await adb.openPort(device);
        if (generation != _connection) {
          await _removePort(device, port);
          return;
        }
        _port = port;
        if (oldPort != null && oldPort != port) {
          await _removePort(device, oldPort);
        }
      } catch (_) {
        // A subsequent poll or USB enumeration will retry the handoff.
      }
    });
    _recovery = recovery;
    try {
      await recovery;
    } finally {
      if (_recovery == recovery) _recovery = null;
    }
  }

  Future<void> _clearConnection() async {
    final device = _device;
    final port = _port;
    _connectFailures = 0;
    _lastRecovery = null;
    _receive = null;
    _device = null;
    _port = null;
    _token = null;
    final recovery = _recovery;
    await _removeRelayReverse();
    await Future.wait([
      if (device != null && port != null) _removePort(device, port),
      ?recovery,
    ]);
  }

  /// 建立（或补建）手机→电脑的反向端口。失败只记原因，不影响主链路：
  /// 少了这条通道只是少一条特权车道，索引照样同步。
  Future<void> _ensureRelayReverse(DesktopDevice device) async {
    final port = relayTargetPort;
    if (port == null) return;
    if (_relaySerial == device.serial) return;
    try {
      await adb.reverse(device, port);
      _relaySerial = device.serial;
      relayError = null;
    } catch (error) {
      _relaySerial = null;
      relayError = '反向端口建立失败：$error';
    }
  }

  Future<void> _removeRelayReverse() async {
    final serial = _relaySerial;
    final port = relayTargetPort;
    _relaySerial = null;
    if (serial == null || port == null) return;
    try {
      await adb.reverseRemove(DesktopDevice(serial, '', 'device'), port);
    } catch (_) {
      // USB 拔掉后转发规则可能已经不存在了，忽略即可。
    }
  }
  Future<void> _removePort(DesktopDevice device, int port) async {
    try {
      await adb.closePort(device, port);
    } catch (_) {
      // The USB connection can disappear before the forwarding rule is removed.
    }
  }

  /// 手机随帧下发的只读状态（深度索引 / 系统分区 / 紧凑数据库 / root / 存储权限 /
  /// 监听模式 / 条目数 / 特权层级）。没有收到过帧时为 null。
  Map<String, Object?>? get lastSettings => _settings;

  /// 单独向手机要一次设置快照（`SETTINGS` 命令），拿到就顺带更新 [lastSettings]。
  Future<Map<String, Object?>> requestSettings() async {
    final reply = await _control('settings');
    final settings = switch (reply['settings']) {
      final Map<Object?, Object?> value => value.cast<String, Object?>(),
      _ => const <String, Object?>{},
    };
    if (settings.isNotEmpty) _settings = settings;
    return settings;
  }

  /// 让手机按当前扫描配置重建索引（`REBUILD` 命令）。已经在扫时抛 [StateError]，带原因。
  Future<void> requestRebuild() async {
    final reply = await _control('rebuild');
    if (reply['started'] != true) {
      throw StateError(
        switch (reply['reason']) {
          final String value => value,
          _ => '手机端正在扫描或重建索引，请稍后再试。',
        },
      );
    }
  }

  /// 让手机立刻做一次增量对账（`SYNC` 命令）。对账要跑几秒，手机只回「已开始」。
  Future<void> requestSync() async {
    final reply = await _control('sync');
    if (reply['ok'] != true) {
      throw StateError('手机端拒绝了这次同步。');
    }
  }

  /// 控制请求体：`settings` 额外带上中转端口与令牌，手机据此配置 [RelayShell]。
  Map<String, Object?> _controlBody(String token, String command) => {
        'token': token,
        'command': command,
        if (command == 'settings' && relayTargetPort != null)
          'relayPort': relayTargetPort!,
        if (command == 'settings' && relayToken != null)
          'relayToken': relayToken!,
      };

  /// 控制类命令共用一条连接：发一行 JSON，读一行 JSON，然后关掉。
  Future<Map<String, Object?>> _control(String command) async {
    final port = _port;
    final token = _token;
    if (port == null || token == null) {
      throw StateError('手机没有连接。');
    }
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: const Duration(seconds: 5),
    );
    try {
      socket.add(utf8.encode('${jsonEncode(_controlBody(token, command))}\n'));
      await socket.flush();
      final line = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 15));
      return decodeControlReply(jsonDecode(line));
    } on SocketException {
      throw StateError('无法连接手机上的 ViewFile。请检查 USB 连接。');
    } on TimeoutException {
      throw StateError('手机没有回应这次操作。');
    } finally {
      socket.destroy();
    }
  }
}

class _Response {
  const _Response(
    this.mode,
    this.epoch,
    this.revision,
    this.base,
    this.count,
    this.error,
    this.index,
    this.changes,
    this.settings,
  );
  final String mode;
  final String epoch;
  final int revision;
  final int base;
  final int count;
  final String? error;
  final DesktopIndex? index;
  final Map<int, DesktopEntry?>? changes;

  /// 帧头里的手机侧状态（`settings`），没有就是 null。
  final Map<String, Object?>? settings;
}

// Take identifiers only into the isolate. The full validated tree is transferred
// back as the isolate exits, which avoids copying the existing Windows tree.
Future<_Response> _transferInIsolate(
  int port,
  String token,
  String? epoch,
  int? revision,
) => Isolate.run(() => _readIndex(port, token, epoch, revision));

Future<_Response> _readIndex(
  int port,
  String token,
  String? epoch,
  int? revision,
) async {
  final socket = await Socket.connect(
    InternetAddress.loopbackIPv4,
    port,
    timeout: const Duration(seconds: 5),
  );
  StreamIterator<String>? iterator;
  try {
    socket.add(
      utf8.encode(
        '${jsonEncode({'token': token, 'epoch': ?epoch, 'revision': ?revision, if (epoch != null && revision != null) 'waitMs': 1200})}\n',
      ),
    );
    await socket.flush();
    final lines = socket
        .timeout(const Duration(seconds: 45))
        .cast<List<int>>()
        .transform(gzip.decoder)
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final input = iterator = StreamIterator(lines);
    if (!await input.moveNext()) {
      throw const FormatException('手机端尚未开启索引共享。');
    }
    final head = jsonDecode(input.current);
    if (head is! Map<String, dynamic> || head['version'] != 1) {
      throw const FormatException('手机端索引协议版本不兼容。');
    }
    final mode = head['mode'];
    final serverEpoch = head['epoch'];
    final serverRevision = head['revision'];
    final base = head['base'];
    final count = head['entries'];
    final error = head['error'];
    if (mode is! String ||
        !const {'full', 'delta', 'same', 'waiting', 'error'}.contains(mode) ||
        serverEpoch is! String ||
        serverRevision is! int ||
        base is! int ||
        count is! int ||
        count < 0 ||
        (error != null && error is! String) ||
        serverRevision < 0) {
      throw const FormatException('手机端索引标头格式有误。');
    }

    final full = mode == 'full' ? <int, DesktopEntry>{} : null;
    final delta = mode == 'delta' ? <int, DesktopEntry?>{} : null;
    var completed = false;
    while (await input.moveNext()) {
      if (completed || input.current.length > 65536) {
        throw const FormatException('手机索引包含多余或超长条目。');
      }
      final frame = jsonDecode(input.current);
      if (frame is Map<String, dynamic> && frame['done'] == true) {
        completed = true;
      } else if (frame is List<Object?> && (full != null || delta != null)) {
        if (frame.length == 1 && frame.first is int && delta != null) {
          final id = frame.first as int;
          if (id <= 0 || delta.containsKey(id)) {
            throw const FormatException('手机索引包含重复或无效的删除条目。');
          }
          delta[id] = null;
        } else {
          final row = DesktopEntry.fromRecord(frame);
          if (full != null) {
            if (full.containsKey(row.id) || full.length >= count) {
              throw const FormatException('手机索引包含重复或多余的条目。');
            }
            full[row.id] = row;
          } else {
            if (delta!.containsKey(row.id)) {
              throw const FormatException('手机索引增量包含重复条目。');
            }
            delta[row.id] = row;
          }
        }
      } else {
        throw const FormatException('手机索引包含意外的数据。');
      }
    }
    if (!completed || (full != null && full.length != count)) {
      throw const FormatException('手机索引传输中断或条目数不符。');
    }

    final settings = settingsFromHead(head);
    return _Response(
      mode,
      serverEpoch,
      serverRevision,
      base,
      count,
      error as String?,
      full == null ? null : DesktopIndex(serverEpoch, serverRevision, full),
      delta,
      settings,
    );
  } finally {
    await iterator?.cancel();
    socket.destroy();
  }
}
