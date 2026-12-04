import 'package:flutter/services.dart';

/// Keeps the native title bar in step with the app theme.
///
/// The runner answers one method on `viewfile/window` (see
/// `windows/runner/flutter_window.cpp`). Calls are ignored where no runner is
/// attached, such as in widget tests.
class WindowChrome {
  WindowChrome._();

  static const _channel = MethodChannel('viewfile/window');

  /// Last request sent, so a theme that has not changed costs nothing.
  static (bool, int, int)? _applied;

  static Future<void> apply({
    required bool dark,
    required Color background,
    required Color foreground,
  }) async {
    final request = (dark, background.toARGB32(), foreground.toARGB32());
    if (request == _applied) return;
    _applied = request;
    try {
      await _channel.invokeMethod<void>('setTitleBarTheme', {
        'dark': dark ? 1 : 0,
        'background': background.toARGB32(),
        'foreground': foreground.toARGB32(),
      });
    } on MissingPluginException {
      // No native runner (tests); nothing to colour.
    } on PlatformException {
      // Colouring is cosmetic; never let it break the app.
    }
  }
}
