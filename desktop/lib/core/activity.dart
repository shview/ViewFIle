import 'package:flutter/foundation.dart';

/// Long-running work that should not be cut off by closing the window:
/// transfers, renames, deletes and exports. The shell asks before exiting
/// while anything registered here is still running.
class DesktopActivity extends ChangeNotifier {
  DesktopActivity._();

  static final instance = DesktopActivity._();

  var _running = 0;

  int get running => _running;

  bool get isActive => _running > 0;

  /// Runs [action] while counted as active, however it ends.
  Future<T> run<T>(Future<T> Function() action) async {
    _running++;
    notifyListeners();
    try {
      return await action();
    } finally {
      _running--;
      notifyListeners();
    }
  }
}
