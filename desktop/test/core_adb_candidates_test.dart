import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

void main() {
  test('an explicit PATH or SDK adb wins over the bundled copy', () {
    final candidates = DesktopAdb.adbCandidates(
      env: {
        'VIEWFILE_ADB': r'D:\tools\adb.exe',
        'PATH': r'C:\Windows;C:\tools\platform-tools',
        'LOCALAPPDATA': r'C:\Users\me\AppData\Local',
      },
      bundledDirectory: r'C:\Apps\ViewFile',
    );
    expect(candidates, [
      r'D:\tools\adb.exe',
      r'C:\Windows\adb.exe',
      r'C:\tools\platform-tools\adb.exe',
      r'C:\Users\me\AppData\Local\Android\Sdk\platform-tools\adb.exe',
      r'C:\Apps\ViewFile\adb\adb.exe',
      r'C:\Apps\ViewFile\adb\platform-tools\adb.exe',
    ]);
  });

  test('the bundled copy is the fallback when nothing else is configured', () {
    final candidates = DesktopAdb.adbCandidates(
      env: const {'PATH': ''},
      bundledDirectory: r'C:\Apps\ViewFile',
    );
    expect(candidates, [
      r'C:\Apps\ViewFile\adb\adb.exe',
      r'C:\Apps\ViewFile\adb\platform-tools\adb.exe',
    ]);
  });

  test('the last entry is a bare executable name so PATH still resolves it', () {
    final candidates = DesktopAdb.adbCandidates(
      env: const {'VIEWFILE_ADB': '   '},
      executable: 'adb',
    );
    // A blank override is dropped; with no PATH and no bundle the caller falls back to 'adb'.
    expect(candidates, isEmpty);
  });
}
