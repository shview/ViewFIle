import 'package:flutter/services.dart';

/// Talks to the native window runner over `viewfile/window`.
///
/// The runner answers the methods below (see
/// `windows/runner/flutter_window.cpp`) and pushes `stateChanged` back when the
/// window is maximized or restored. Calls are ignored where no runner is
/// attached, such as in widget tests, so the app never has to check first.
class WindowChrome {
  WindowChrome._();

  static const _channel = MethodChannel('viewfile/window');

  /// Last request sent, so a theme that has not changed costs nothing.
  static (bool, int, int)? _applied;

  /// Whoever wants to know when the window is maximized or restored.
  static ValueChanged<bool>? _stateListener;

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

  /// Sends one of the runner's window commands. A null listener unsubscribes.
  static void setStateListener(ValueChanged<bool>? listener) {
    _stateListener = listener;
    _channel.setMethodCallHandler(listener == null ? null : _handleCall);
  }

  static Future<Object?> _handleCall(MethodCall call) async {
    if (call.method != 'stateChanged') return null;
    final arguments = call.arguments;
    if (arguments is Map && arguments['maximized'] is bool) {
      _stateListener?.call(arguments['maximized']! as bool);
    }
    return null;
  }

  /// Asks the runner to do something with the window.
  static Future<void> _command(String action) async {
    try {
      await _channel.invokeMethod<void>('windowCommand', {'action': action});
    } on MissingPluginException {
      // No native runner (tests); the buttons do nothing.
    } on PlatformException {
      // A window that is already gone has nothing left to command.
    }
  }

  static Future<void> minimize() => _command('minimize');

  /// 让原生层起一次系统移动循环（拖动窗口）。Flutter 侧先拿到鼠标按下，
  /// 系统再接管拖动与 Aero Snap；已最大化时原生层会先按光标位置还原。
  static Future<void> startDrag() => _command('drag');

  static Future<void> close() => _command('close');

  /// Maximize, or restore when already maximized. The runner keeps the truth;
  /// ask it first instead of trusting a cached flag.
  static Future<void> toggleMaximize() async {
    await _command(await isMaximized() ? 'restore' : 'maximize');
  }

  static Future<bool> isMaximized() async {
    try {
      final state = await _channel.invokeMethod<Map<Object?, Object?>>(
        'windowState',
      );
      return state?['maximized'] == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
