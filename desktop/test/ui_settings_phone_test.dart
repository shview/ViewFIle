import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/ui/design.dart';
import 'package:viewfile_desktop/ui/kit.dart';
import 'package:viewfile_desktop/ui/settings_page.dart';

/// 手机设置区块接上真实数据之后的样子：三项开关、权限、条目数、监听模式与特权层级
/// 都要显示出来，且「重建索引」可点；点它必须真的回调（由调用方去发 REBUILD）。
Widget _host(Widget child, {bool dark = true}) => MaterialApp(
  theme: viewFileTheme(dark: dark),
  home: Scaffold(body: Center(child: child)),
);

SettingsPageState _phone({
  bool? deep = true,
  bool? system = false,
  bool? compact = true,
  bool? root = false,
  bool? storage = true,
  String? watch = 'inotify',
  String? tier = 'adb-shell',
  int? entries = 441096,
}) => SettingsPageState(
  appearance: ThemeMode.system,
  logToFile: false,
  logPath: '/tmp/viewfile.log',
  phoneConnected: true,
  health: '在线',
  entries: entries,
  deepIndex: deep,
  systemPartitions: system,
  compactDatabase: compact,
  rootGranted: root,
  storageGranted: storage,
  watcherMode: watch,
  privilegeTier: tier,
  adbPrivilege: '已启用（shell 身份，重启前有效）',
);

void main() {
  testWidgets('手机设置区块显示真实开关与状态', (tester) async {
    await tester.pumpWidget(
      _host(
        SettingsPage(
          state: _phone(),
          onAppearance: (_) {},
          onLogToFile: (_) {},
        ),
      ),
    );

    // 三项开关与权限都渲染成「已开启 / 已关闭」，不是「不可用」。
    expect(find.text('深度索引'), findsOneWidget);
    expect(find.text('已开启'), findsWidgets);
    expect(find.text('已关闭'), findsWidgets);
    expect(find.text('441096'), findsOneWidget);
    expect(find.text('inotify'), findsOneWidget);
    // 特权层级用中文说法，不把枚举名丢给用户。
    expect(find.text('ADB 授权（shell 身份）'), findsOneWidget);
    expect(find.text('当前连接信息不足。'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重建索引在拿到手机设置后可点，并触发回调', (tester) async {
    var rebuilt = 0;
    var synced = 0;
    await tester.pumpWidget(
      _host(
        SettingsPage(
          state: _phone(),
          onAppearance: (_) {},
          onLogToFile: (_) {},
          onSyncNow: () => synced++,
          onRebuildIndex: () => rebuilt++,
        ),
      ),
    );

    final rebuild = find.byKey(const ValueKey('settings-rebuild-index'));
    expect(rebuild, findsOneWidget);
    await tester.tap(rebuild);
    await tester.pump();
    expect(rebuilt, 1);

    await tester.tap(find.byKey(const ValueKey('settings-sync-now')));
    await tester.pump();
    expect(synced, 1);
  });

  testWidgets('未连接时整块降级而不是塞一堆未知', (tester) async {
    await tester.pumpWidget(
      _host(
        SettingsPage(
          state: const SettingsPageState(
            appearance: ThemeMode.system,
            logToFile: false,
            logPath: '/tmp/viewfile.log',
            phoneConnected: false,
          ),
          onAppearance: (_) {},
          onLogToFile: (_) {},
          onRebuildIndex: () {},
        ),
      ),
    );
    expect(find.text('当前没有连接手机。'), findsOneWidget);
    final rebuild = tester.widget<VfButton>(
      find.byKey(const ValueKey('settings-rebuild-index')),
    );
    expect(rebuild.onPressed, isNull, reason: '未连接时重建索引必须禁用');
  });

  testWidgets('拿不到三项开关时显示「当前连接信息不足」', (tester) async {
    await tester.pumpWidget(
      _host(
        SettingsPage(
          state: SettingsPageState(
            appearance: ThemeMode.system,
            logToFile: false,
            logPath: '/tmp/viewfile.log',
            phoneConnected: true,
            entries: 12,
          ),
          onAppearance: (_) {},
          onLogToFile: (_) {},
        ),
      ),
    );
    expect(find.text('当前连接信息不足。'), findsOneWidget);
  });
}
