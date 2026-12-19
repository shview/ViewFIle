import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

/// 桌面端↔手机 companion socket 的控制类编码：一行 JSON 请求、一行 JSON 应答，
/// 字段名与手机侧 `DesktopCommands.kt` 保持一致。
void main() {
  group('control request', () {
    test('carries the pairing token and the command name', () {
      expect(controlRequestJson('abc123', 'settings'), {
        'token': 'abc123',
        'command': 'settings',
      });
      expect(controlRequestJson('abc123', 'rebuild')['command'], 'rebuild');
    });
  });

  group('control reply', () {
    test('returns the reply when ok is true', () {
      final reply = decodeControlReply({'ok': true, 'started': true});
      expect(reply['started'], isTrue);
    });

    test('throws a readable error when the phone refuses', () {
      expect(
        () => decodeControlReply({'ok': false, 'error': 'unknown command'}),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'unknown command',
          ),
        ),
      );
    });

    test('refusal without a reason still explains itself', () {
      expect(
        () => decodeControlReply({'ok': false}),
        throwsA(isA<StateError>()),
      );
    });

    test('non-object payloads are format errors', () {
      expect(
        () => decodeControlReply('nope'),
        throwsA(isA<FormatException>()),
      );
      expect(() => decodeControlReply(null), throwsA(isA<FormatException>()));
    });
  });

  group('frame settings', () {
    test('reads the map the phone sends inside the frame head', () {
      final settings = settingsFromHead({
        'mode': 'full',
        'settings': <Object?, Object?>{
          'deep': true,
          'system': false,
          'compact': true,
          'root': true,
          'storage': null,
          'watch': 'inotify',
          'entries': 441096,
          'tier': 'ADB_SHELL',
          'indexStaleMs': 1200,
        },
      });
      expect(settings, isNotNull);
      expect(settings!['deep'], isTrue);
      expect(settings['system'], isFalse);
      expect(settings['storage'], isNull);
      expect(settings['watch'], 'inotify');
      expect(settings['entries'], 441096);
      expect(settings['tier'], 'ADB_SHELL');
    });

    test('missing or malformed settings degrade to null', () {
      expect(settingsFromHead({'mode': 'delta'}), isNull);
      expect(settingsFromHead({'settings': 'nope'}), isNull);
      expect(settingsFromHead({'settings': null}), isNull);
    });
  });
}
