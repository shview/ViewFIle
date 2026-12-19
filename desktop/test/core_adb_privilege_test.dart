import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/adb_privilege.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

class _FakeAdb extends DesktopAdb {
  _FakeAdb(this.respond) : super(executable: 'adb');

  final String Function(List<String> args) respond;
  final calls = <List<String>>[];

  @override
  Future<String> run(
    List<String> args, {
    DesktopDevice? device,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    calls.add(args);
    return respond(args);
  }
}

const _device = DesktopDevice('SERIAL', 'PLC110', 'device');

String Function(List<String>) _responderWith({
  required int pingHits,
  required String pingReply,
  String? apkPath,
  String? abi,
  String scriptLength = '10864',
}) {
  var pings = 0;
  return (args) {
    final joined = args.join(' ');
    if (joined.contains('--ping')) {
      pings++;
      return pings >= pingHits ? pingReply : '';
    }
    if (joined.contains('getprop')) return abi ?? 'arm64-v8a\n';
    if (joined.contains('pm path')) return apkPath ?? 'package:/data/app/~~a==/pkg-b==/base.apk\n';
    if (joined.contains('push')) return '';
    if (joined.contains('chmod')) return '';
    if (joined.contains('wc -c')) return '$scriptLength /data/local/tmp/vfwatch-adb\n';
    return '';
  };
}

void main() {
  test('ABI and library path are derived like the install layout', () {
    expect(libDirForAbi('arm64-v8a'), 'arm64');
    expect(libDirForAbi('ARM64-V8A '), 'arm64');
    expect(libDirForAbi('armeabi-v7a'), 'arm');
    expect(libDirForAbi('x86_64'), 'x86_64');
    expect(libDirForAbi(''), 'arm64');
    expect(
      nativeLibraryPath('/data/app/~~a==/pkg-b==/base.apk', 'arm64-v8a'),
      '/data/app/~~a==/pkg-b==/lib/arm64/libvfwatch.so',
    );
  });

  test('daemon commands are quiet and detach from the adb session', () {
    expect(pingCommand(defaultRemotePath), '/data/local/tmp/vfwatch-adb --ping');
    expect(
      startDaemonCommand(defaultRemotePath),
      'setsid /data/local/tmp/vfwatch-adb --serve </dev/null >/dev/null 2>&1 & echo started',
    );
  });

  test('an already running daemon is left alone', () async {
    final adb = _FakeAdb(_responderWith(pingHits: 1, pingReply: 'PONG'));
    final status = await AdbPrivilege.ensure(
      adb: adb,
      device: _device,
      readLibrary: (path) async => <int>[1, 2, 3],
    );
    expect(status.state, AdbPrivilegeState.enabled);
    // 只探活了一次：没有 push / chmod / setsid。
    expect(adb.calls.length, 1);
    expect(adb.calls.single.join(' '), contains('--ping'));
  });

  test('installs the helper and starts it when nothing answers', () async {
    final adb = _FakeAdb(
      _responderWith(pingHits: 3, pingReply: 'PONG'),
    );
    final status = await AdbPrivilege.ensure(
      adb: adb,
      device: _device,
      readLibrary: (path) async => List<int>.filled(4, 7),
      retryDelay: const Duration(milliseconds: 1),
    );
    expect(status.state, AdbPrivilegeState.enabled);
    final joined = adb.calls.map((call) => call.join(' ')).toList();
    expect(joined.where((call) => call.contains('getprop')).length, 1);
    expect(joined.where((call) => call.contains('pm path')).length, 1);
    expect(joined.where((call) => call.contains('push')).length, 1);
    expect(joined.any((call) => call.contains('chmod 755 /data/local/tmp/vfwatch-adb')), isTrue);
    expect(joined.any((call) => call.contains('setsid')), isTrue);
  });

  test('a phone without the app reports why instead of throwing', () async {
    final adb = _FakeAdb(_responderWith(
      pingHits: 99,
      pingReply: '',
      apkPath: '',
    ));
    final status = await AdbPrivilege.ensure(
      adb: adb,
      device: _device,
      readLibrary: (path) async => <int>[1],
      retryDelay: const Duration(milliseconds: 1),
    );
    expect(status.state, AdbPrivilegeState.failed);
    expect(status.reason, contains('没找到 ViewFile'));
    expect(status.label, startsWith('启动失败：'));
  });

  test('a helper that starts but never answers is reported as a failure', () async {
    final adb = _FakeAdb(_responderWith(pingHits: 99, pingReply: ''));
    final status = await AdbPrivilege.ensure(
      adb: adb,
      device: _device,
      attempts: 2,
      retryDelay: const Duration(milliseconds: 1),
      readLibrary: (path) async => List<int>.filled(4, 1),
    );
    expect(status.state, AdbPrivilegeState.failed);
    expect(status.reason, contains('探活没有回应'));
  });

  test('a read failure from the phone surfaces its reason', () async {
    final adb = _FakeAdb(_responderWith(pingHits: 99, pingReply: ''));
    final status = await AdbPrivilege.ensure(
      adb: adb,
      device: _device,
      readLibrary: (path) async => throw StateError('读取手机上的原生库失败（rc=1）'),
    );
    expect(status.state, AdbPrivilegeState.failed);
    expect(status.reason, contains('读取手机上的原生库失败'));
  });

  test('a size mismatch after push is not accepted silently', () async {
    final adb = _FakeAdb(_responderWith(
      pingHits: 99,
      pingReply: '',
      scriptLength: '999',
    ));
    final status = await AdbPrivilege.ensure(
      adb: adb,
      device: _device,
      readLibrary: (path) async => List<int>.filled(4, 1),
    );
    expect(status.state, AdbPrivilegeState.failed);
    expect(status.reason, contains('长度不符'));
  });
}
