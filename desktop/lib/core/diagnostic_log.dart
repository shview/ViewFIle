import 'dart:io';

/// 桌面端诊断日志：把程序在做什么、为什么失败写到文件里。
///
/// 开关：环境变量 `VIEWFILE_LOG`（`1` 用默认目录，或者是具体路径）。界面里的持久化
/// 开关以后接上 `initFile` 即可。
///
/// 现在最主要的用途：桌面端连手机失败时界面只显示一句横幅，异常栈看不到；打开它之后，
/// 索引导入失败的原因（声明条目数、实际可达行数、出问题的行）会落到文件里。
class DesktopLog {
  DesktopLog._();

  static const _maxBytes = 5 * 1024 * 1024;
  static const _keepFiles = 3;

  /// 敏感字段一律脱敏。
  static const tokenKeys = ['token', 'pairToken', 'viewfile_desktop_token'];

  static File? _file;

  static bool get enabled => _file != null;

  /// 持久化开关的标记文件：设置页把开关写在这里，下次启动也就跟着开。
  static File get _marker => File('${_settingsDirectory()}\\diagnostic-log-on');

  static String _settingsDirectory() {
    final appData = Platform.environment['LOCALAPPDATA'] ??
        Platform.environment['HOME'] ??
        Directory.systemTemp.path;
    return '$appData\\ViewFile Desktop';
  }

  /// 设置页用这个开关：写标记 + 立即生效（`initFile`）。
  static void setEnabled(bool enabled) {
    try {
      final marker = _marker;
      marker.parent.createSync(recursive: true);
      if (enabled) {
        if (!marker.existsSync()) marker.createSync(recursive: true);
        initFile(defaultPath());
      } else {
        if (marker.existsSync()) marker.deleteSync();
        initFile(null);
      }
    } catch (_) {
      // 写标记失败不影响当前会话里已经打开/关闭的状态。
    }
  }

  /// 持久化开关当前是否为开。
  static bool get persistedEnabled {
    try {
      return _marker.existsSync();
    } catch (_) {
      return false;
    }
  }
  static void initFromEnvironment() {
    final value = Platform.environment['VIEWFILE_LOG']?.trim();
    if (persistedEnabled && (value == null || value.isEmpty)) {
      initFile(defaultPath());
      return;
    }
    if (value == null || value.isEmpty || value == '0') return;
    initFile(value == '1' ? defaultPath() : value);
  }

  static String defaultPath() {
    final appData = Platform.environment['LOCALAPPDATA'] ??
        Platform.environment['HOME'] ??
        Directory.systemTemp.path;
    return '$appData\\ViewFile Desktop\\logs\\viewfile-${stamp(DateTime.now())}.log';
  }

  static void initFile(String? path) {
    if (path == null) {
      _file = null;
      return;
    }
    try {
      final file = File(path);
      file.parent.createSync(recursive: true);
      if (!file.existsSync()) file.createSync(recursive: true);
      _file = file;
    } catch (_) {
      _file = null;
    }
  }

  static void info(String message) => _write('I', message, null, null);

  static void warn(String message, [Object? error, StackTrace? stack]) =>
      _write('W', message, error, stack);

  static void error(String message, [Object? error, StackTrace? stack]) =>
      _write('E', message, error, stack);

  static void _write(
    String level,
    String message,
    Object? error,
    StackTrace? stack,
  ) {
    final file = _file;
    if (file == null) return;
    try {
      if (file.existsSync() && file.lengthSync() > _maxBytes) rotate(file);
      final buffer = StringBuffer(
        '${stamp(DateTime.now(), withMillis: true)} $level ${redact(message)}',
      );
      if (error != null) buffer.write(' | ${redact('$error')}');
      if (stack != null) buffer.write('\n${redact('$stack')}');
      buffer.write('\n');
      file.writeAsStringSync('$buffer', mode: FileMode.append, flush: true);
    } catch (_) {
      // 记日志本身不能影响主流程。
    }
  }

  /// 超过上限就轮转：当前文件改名成 `<path>.1`，最多保留 [_keepFiles] 个。
  static void rotate(File file) {
    final base = file.path;
    for (var index = _keepFiles - 1; index >= 1; index--) {
      final from = File('$base.$index');
      if (!from.existsSync()) continue;
      from.renameSync('$base.${index + 1}');
    }
    file.renameSync('$base.1');
    File(base).createSync(recursive: true);
  }

  /// `"token":"abc"` → `"token":"<redacted>"`（`key=value` 也一样）。
  static String redact(String text) {
    var result = text;
    for (final key in tokenKeys) {
      final pattern = RegExp(
        '(${RegExp.escape(key)}\\s*[=:]\\s*)(?:"[^"]*"|\'[^\']*\'|[A-Za-z0-9._~+/-]+)',
      );
      result = result.replaceAllMapped(
        pattern,
        (match) => '${match.group(1)}<redacted>',
      );
    }
    return result;
  }

  static String stamp(DateTime now, {bool withMillis = false}) {
    String two(int value) => '$value'.padLeft(2, '0');
    final base = '${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}';
    return withMillis
        ? '$base.${now.millisecond.toString().padLeft(3, '0')}'
        : base;
  }
}
