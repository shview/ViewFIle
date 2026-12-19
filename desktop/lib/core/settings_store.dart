import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// 桌面端的本地设置：adb 路径与预览上限。
///
/// 外观偏好不在这里——它一直由快照存储（`DesktopSnapshotStore.loadAppearance`）保存，
/// 这里只放「最近新增的两项」，两者互不影响。文件是 `Settings.json`，写临时名再改名，
/// 中途失败不会留下半份配置。
class AppSettings {
  const AppSettings({
    this.adbPath,
    this.textLimitBytes,
    this.imageLimitBytes,
  });

  static const empty = AppSettings();

  /// 用户指定的 adb 可执行文件（优先级最高，见 `DesktopAdb.adbCandidates`）。
  final String? adbPath;

  /// 文本 / 图片预览的上限，null 表示用默认值。
  final int? textLimitBytes;
  final int? imageLimitBytes;

  AppSettings copyWith({
    String? adbPath,
    int? textLimitBytes,
    int? imageLimitBytes,
    bool clearAdb = false,
  }) => AppSettings(
    adbPath: clearAdb ? null : (adbPath ?? this.adbPath),
    textLimitBytes: textLimitBytes ?? this.textLimitBytes,
    imageLimitBytes: imageLimitBytes ?? this.imageLimitBytes,
  );

  Map<String, Object?> toJson() => {
    'adbPath': adbPath,
    'textLimitBytes': textLimitBytes,
    'imageLimitBytes': imageLimitBytes,
  };

  static AppSettings fromJson(Map<String, Object?> json) => AppSettings(
    adbPath: switch (json['adbPath']) {
      final String value when value.trim().isNotEmpty => value,
      _ => null,
    },
    textLimitBytes: _int(json['textLimitBytes']),
    imageLimitBytes: _int(json['imageLimitBytes']),
  );

  static int? _int(Object? value) => switch (value) {
    final int number when number > 0 => number,
    _ => null,
  };

  @override
  bool operator ==(Object other) =>
      other is AppSettings &&
      other.adbPath == adbPath &&
      other.textLimitBytes == textLimitBytes &&
      other.imageLimitBytes == imageLimitBytes;

  @override
  int get hashCode => Object.hash(adbPath, textLimitBytes, imageLimitBytes);
}

class DesktopSettingsStore {
  DesktopSettingsStore(this.directory)
    : _file = File('$directory${Platform.pathSeparator}Settings.json');

  final String directory;
  final File _file;

  Future<AppSettings> load() async {
    try {
      if (!await _file.exists()) return AppSettings.empty;
      final decoded = jsonDecode(await _file.readAsString());
      if (decoded is! Map<String, Object?>) return AppSettings.empty;
      return AppSettings.fromJson(decoded);
    } catch (_) {
      // 配置坏了就当没配过，不让它挡住启动。
      return AppSettings.empty;
    }
  }

  Future<void> save(AppSettings settings) async {
    await _file.parent.create(recursive: true);
    final temp = File(
      '${_file.path}.${Random.secure().nextInt(1 << 30)}.tmp',
    );
    await temp.writeAsString(jsonEncode(settings.toJson()), flush: true);
    await temp.rename(_file.path);
  }
}
