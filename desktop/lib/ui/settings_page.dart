import 'dart:io';

import 'package:flutter/material.dart';

import '../core/diagnostic_log.dart';
import 'design.dart';
import 'kit.dart';

/// 设置页要显示的状态。全部由调用方（`main.dart`）从现有字段组装，
/// 页面本身不碰任何通道，因此可以直接在测试里构造。
class SettingsPageState {
  const SettingsPageState({
    required this.appearance,
    required this.logToFile,
    required this.logPath,
    required this.phoneConnected,
    this.health,
    this.entries,
    this.deepIndex,
    this.systemPartitions,
    this.compactDatabase,
    this.rootGranted,
    this.storageGranted,
    this.watcherMode,
    this.privilegeTier,
    this.adbPrivilege,
  });

  final ThemeMode appearance;
  final bool logToFile;
  final String logPath;

  /// 手机是否连着；连着才可能拿到下面那些值。
  final bool phoneConnected;
  final String? health;
  final int? entries;

  /// 手机端的三个索引开关；`null` 表示当前通道拿不到（页面显示「当前连接信息不足」）。
  final bool? deepIndex;
  final bool? systemPartitions;
  final bool? compactDatabase;
  final bool? rootGranted;
  final bool? storageGranted;

  /// 监听模式（fanotify / inotify / …）；`null` 表示未知。
  final String? watcherMode;

  /// 手机端当前的特权层级（root / shizuku / adb-shell / none）。
  final String? privilegeTier;

  /// 「ADB 授权」通道状态（桌面端用 adb 拉起的 shell 守护进程）；null 表示还没探测。
  final String? adbPrivilege;

  /// 三个开关是否至少有值可显示。
  bool get hasPhoneSettings =>
      deepIndex != null ||
      systemPartitions != null ||
      compactDatabase != null;

  static const unknown = SettingsPageState(
    appearance: ThemeMode.system,
    logToFile: false,
    logPath: '（未知）',
    phoneConnected: false,
  );
}

/// 设置页内容（不含弹层外壳，便于单测直接 pump）。
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.state,
    required this.onAppearance,
    required this.onLogToFile,
    this.onOpenLogDirectory,
    this.onSyncNow,
    this.onRebuildIndex,
  });

  final SettingsPageState state;
  final ValueChanged<ThemeMode> onAppearance;
  final ValueChanged<bool> onLogToFile;
  final VoidCallback? onOpenLogDirectory;
  final VoidCallback? onSyncNow;
  final VoidCallback? onRebuildIndex;

  /// 与侧栏那份一致的三段外观选项。
  static const appearances = [
    (ThemeMode.light, Icons.light_mode_outlined, '浅色'),
    (ThemeMode.dark, Icons.dark_mode_outlined, '深色'),
    (ThemeMode.system, Icons.brightness_auto_outlined, '跟随系统'),
  ];

  @override
  Widget build(BuildContext context) {
    final c = WorkspaceColors.of(context);
    return Container(
      key: const ValueKey('settings-page'),
      width: 520,
      constraints: const BoxConstraints(maxHeight: 560),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: c.line),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
            child: Row(
              children: [
                Expanded(child: Text('设置', style: VfText.title(c.ink))),
                VfIconButton(
                  icon: Icons.close,
                  size: 26,
                  iconSize: 14,
                  tooltip: '关闭',
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              ],
            ),
          ),
          Divider(height: 1, color: c.line),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const VfSectionLabel('外观'),
                  VfSegmented<ThemeMode>(
                    key: const ValueKey('settings-appearance'),
                    value: state.appearance,
                    options: appearances,
                    onChanged: onAppearance,
                  ),
                  const SizedBox(height: 18),
                  const VfSectionLabel('诊断日志'),
                  _toggleRow(
                    c,
                    key: const ValueKey('settings-log-toggle'),
                    label: '写出诊断日志',
                    value: state.logToFile,
                    onChanged: onLogToFile,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    state.logPath,
                    key: const ValueKey('settings-log-path'),
                    style: VfText.caption(c.tertiary),
                  ),
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: VfButton(
                      key: const ValueKey('settings-open-log'),
                      label: '打开目录',
                      icon: Icons.folder_open,
                      onPressed: state.logToFile ? onOpenLogDirectory : null,
                    ),
                  ),
                  const SizedBox(height: 18),
                  const VfSectionLabel('手机设置'),
                  if (!state.phoneConnected)
                    _hint(c, '当前没有连接手机。')
                  else if (!state.hasPhoneSettings)
                    _hint(c, '当前连接信息不足。')
                  else ...[
                    _valueRow(c, '深度索引', _yesNo(state.deepIndex)),
                    _valueRow(c, '索引系统分区', _yesNo(state.systemPartitions)),
                    _valueRow(c, '紧凑数据库', _yesNo(state.compactDatabase)),
                  ],
                  _valueRow(c, 'root 权限', _yesNo(state.rootGranted)),
                  _valueRow(c, '存储权限', _yesNo(state.storageGranted)),
                  _valueRow(c, '连接状态', state.health ?? '未知'),
                  _valueRow(c, '索引条目数', state.entries == null ? '未知' : '${state.entries}'),
                  _valueRow(c, '监听模式', state.watcherMode ?? '未知'),
                  _valueRow(c, '特权层级', _tierLabel(state.privilegeTier)),
                  _valueRow(c, 'ADB 授权', state.adbPrivilege ?? '未探测'),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      VfButton(
                        key: const ValueKey('settings-sync-now'),
                        label: '立即同步',
                        onPressed: state.phoneConnected ? onSyncNow : null,
                      ),
                      const SizedBox(width: 8),
                      VfButton(
                        key: const ValueKey('settings-rebuild-index'),
                        label: '重建索引',
                        onPressed: state.phoneConnected && state.hasPhoneSettings ? onRebuildIndex : null,
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 手机端上报的特权层级用中文说法，别把枚举名直接丢给用户。
  static String _tierLabel(String? tier) => switch (tier) {
    null => '未知',
    'root' || 'ROOT' => 'root',
    'shizuku' || 'SHIZUKU' => 'Shizuku',
    'adb-shell' || 'ADB_SHELL' => 'ADB 授权（shell 身份）',
    'none' || 'NONE' => '无（仅共享存储）',
    _ => tier,
  };
  static String _yesNo(bool? value) => switch (value) {
    true => '已开启',
    false => '已关闭',
    null => '不可用',
  };

  Widget _hint(WorkspaceColors c, String text) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(text, key: const ValueKey('settings-phone-hint'), style: VfText.caption(c.tertiary)),
  );

  Widget _valueRow(WorkspaceColors c, String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      children: [
        SizedBox(width: 120, child: Text(label, style: VfText.caption(c.secondary))),
        Expanded(child: Text(value, style: VfText.caption(c.ink))),
      ],
    ),
  );

  Widget _toggleRow(
    WorkspaceColors c, {
    required Key key,
    required String label,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) => GestureDetector(
    key: key,
    behavior: HitTestBehavior.opaque,
    onTap: () => onChanged(!value),
    child: Row(
      children: [
        Expanded(child: Text(label, style: VfText.caption(c.secondary))),
        VfChipToggle(
          label: value ? '已开启' : '已关闭',
          selected: value,
          onChanged: (_) => onChanged(!value),
        ),
      ],
    ),
  );
}

/// 打开日志所在目录（Windows 资源管理器）。非 Windows 或目录还不存在时不做事。
void openLogDirectory([String? path]) {
  if (!Platform.isWindows) return;
  final target = path ?? DesktopLog.defaultPath();
  final directory = File(target).parent.path;
  if (!Directory(directory).existsSync()) return;
  Process.run('explorer.exe', [directory]);
}
