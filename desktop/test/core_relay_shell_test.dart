import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/adb.dart';
import 'package:viewfile_desktop/core/relay_shell.dart';

/// 桌面中转的安全边界：只放行只读命令，拒绝重定向/后台/子 shell/写操作。
class _RecordingAdb extends DesktopAdb {
  final List<List<String>> calls = [];

  @override
  Future<String> run(
    List<String> args, {
    DesktopDevice? device,
    Duration timeout = const Duration(seconds: 12),
  }) async {
    calls.add(args);
    return '';
  }
}

/// 与 `PrivilegedBatchListing.kt` 生成的一批列举脚本同形（单行、分号连接）。
const _batchListing = r'''set -- '/storage/emulated/0/Android/data' ; set -o pipefail ; printf 'B1\n%s\0viewfile-section-before|0|0\n' 'viewfile-privileged-section' ; if [ "$#" -gt 0 ]; then printf '%s\0' "$@" | /system/bin/xargs -0 -r -n 200 /system/bin/sh -c 'stat -c "%F|%Y|%s" "$@"' viewfile-probe || exit 1; fi''';

void main() {
  test('allows the shipped batch listing script', () {
    expect(readonlyShellRejection(_batchListing), isNull);
  });

  test('allows a plain read command', () {
    expect(readonlyShellRejection('ls -la /storage/emulated/0/Android/data'), isNull);
    expect(readonlyShellRejection("find '/data/local/tmp' -maxdepth 1 -print"), isNull);
  });

  test('rejects redirection, background, subshell and newlines', () {
    expect(readonlyShellRejection('ls > /sdcard/x'), contains('重定向'));
    expect(readonlyShellRejection('cat a < b'), contains('重定向'));
    expect(readonlyShellRejection('ls & rm x'), contains('后台'));
    expect(readonlyShellRejection('echo \$(rm x)'), contains('命令替换'));
    expect(readonlyShellRejection('ls \n rm x'), contains('换行'));
    expect(readonlyShellRejection('ls `rm x`'), contains('反引号'));
  });

  test('rejects writable operations even without redirection', () {
    expect(readonlyShellRejection('rm -rf /storage/emulated/0/x'), contains('非只读'));
    expect(readonlyShellRejection('stat /x ; mv /x /y'), contains('非只读'));
    expect(readonlyShellRejection('pm install /data/local/tmp/a.apk'), contains('非只读'));
    expect(readonlyShellRejection('settings put global x 1'), contains('非只读'));
  });

  test('rejects commands with no recognisable read verb', () {
    expect(readonlyShellRejection('true'), contains('只读操作'));
    expect(readonlyShellRejection(''), contains('命令为空'));
  });

  test('rejects oversized commands', () {
    final huge = 'ls ${'a' * (97 * 1024)}';
    expect(readonlyShellRejection(huge), contains('过长'));
  });

  test('reverse and reverse-remove are plain adb forwarding calls', () async {
    final adb = _RecordingAdb();
    const device = DesktopDevice('S1', 'Pixel 7', 'device');
    await adb.reverse(device, 51234);
    await adb.reverseRemove(device, 51234);
    expect(adb.calls, [
      ['reverse', 'tcp:51234', 'tcp:51234'],
      ['reverse', '--remove', 'tcp:51234'],
    ]);
  });

  test('the runner refuses a write before touching adb', () async {
    final adb = _RecordingAdb();
    const device = DesktopDevice('S1', 'Pixel 7', 'device');
    expect(
      () => RelayShellRunner(adb).run(device, 'rm -rf /x'),
      throwsA(isA<FormatException>()),
    );
    expect(adb.calls, isEmpty);
  });
}
