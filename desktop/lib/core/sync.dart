import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'adb.dart';
import 'index.dart';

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
  int _connectFailures = 0;
  bool _forceFull = false;
  DateTime? _lastRecovery;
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
    await Future.wait([
      if (device != null && port != null) _removePort(device, port),
      ?recovery,
    ]);
  }

  Future<void> _removePort(DesktopDevice device, int port) async {
    try {
      await adb.closePort(device, port);
    } catch (_) {
      // The USB connection can disappear before the forwarding rule is removed.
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
  );
  final String mode;
  final String epoch;
  final int revision;
  final int base;
  final int count;
  final String? error;
  final DesktopIndex? index;
  final Map<int, DesktopEntry?>? changes;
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

    return _Response(
      mode,
      serverEpoch,
      serverRevision,
      base,
      count,
      error as String?,
      full == null ? null : DesktopIndex(serverEpoch, serverRevision, full),
      delta,
    );
  } finally {
    await iterator?.cancel();
    socket.destroy();
  }
}
