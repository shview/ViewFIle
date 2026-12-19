import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/ui/design.dart';
import 'package:viewfile_desktop/ui/kit.dart';
import 'package:viewfile_desktop/ui/settings_page.dart';

/// 记下外观偏好写到哪，验证「切外观 → 落到存储」这条链。
class _AppearanceRecorder {
  final saved = <String>[];
  void onAppearance(ThemeMode mode) => saved.add(mode.name);
}

Widget _host(Widget child, {bool dark = true}) => MaterialApp(
  theme: viewFileTheme(dark: dark),
  home: Scaffold(body: Center(child: child)),
);

void main() {
  testWidgets('外观三段可以切换，并把选择交给存储', (tester) async {
    final recorder = _AppearanceRecorder();
    var appearance = ThemeMode.system;
    for (final (_, _, label) in SettingsPage.appearances) {
      expect(label, isNotEmpty);
    }
    await tester.pumpWidget(
      _host(
        StatefulBuilder(
          builder: (context, setState) => SettingsPage(
            state: SettingsPageState(
              appearance: appearance,
              logToFile: false,
              logPath: '/tmp/viewfile.log',
              phoneConnected: false,
            ),
            onAppearance: (mode) {
              recorder.onAppearance(mode);
              setState(() => appearance = mode);
            },
            onLogToFile: (_) {},
          ),
        ),
      ),
    );

    await tester.tap(find.byTooltip('深色'));
    await tester.pump();
    expect(recorder.saved, ['dark']);
    expect(appearance, ThemeMode.dark);

    await tester.tap(find.byTooltip('浅色'));
    await tester.pump();
    expect(recorder.saved, ['dark', 'light']);

    await tester.tap(find.byTooltip('跟随系统'));
    await tester.pump();
    expect(recorder.saved, ['dark', 'light', 'system']);
  });

  testWidgets('日志开关会开、关各调用一次，路径文本跟着状态', (tester) async {
    final toggles = <bool>[];
    var logOn = false;
    await tester.pumpWidget(
      _host(
        StatefulBuilder(
          builder: (context, setState) => SettingsPage(
            state: SettingsPageState(
              appearance: ThemeMode.system,
              logToFile: logOn,
              logPath: r'C:\Users\me\ViewFile Desktop\logs\viewfile-1.log',
              phoneConnected: false,
            ),
            onAppearance: (_) {},
            onLogToFile: (value) {
              toggles.add(value);
              setState(() => logOn = value);
            },
            onOpenLogDirectory: () {},
          ),
        ),
      ),
    );

    expect(find.text(r'C:\Users\me\ViewFile Desktop\logs\viewfile-1.log'), findsOneWidget);
    // 关闭状态下「打开目录」不可点。
    final openBefore = tester.widget<VfButton>(find.byKey(const ValueKey('settings-open-log')));
    expect(openBefore.onPressed, isNull);

    await tester.tap(find.byKey(const ValueKey('settings-log-toggle')));
    await tester.pump();
    expect(toggles, [true]);
    expect(logOn, isTrue);
    final openAfter = tester.widget<VfButton>(find.byKey(const ValueKey('settings-open-log')));
    expect(openAfter.onPressed, isNotNull);

    await tester.tap(find.byKey(const ValueKey('settings-log-toggle')));
    await tester.pump();
    expect(toggles, [true, false]);
    expect(logOn, isFalse);
  });

  testWidgets('拿不到手机设置时显示「当前连接信息不足」且动作禁用', (tester) async {
    var synced = 0;
    await tester.pumpWidget(
      _host(
        SettingsPage(
          state: const SettingsPageState(
            appearance: ThemeMode.system,
            logToFile: false,
            logPath: '/tmp/viewfile.log',
            phoneConnected: true,
            health: 'USB 在线',
            entries: 4231,
          ),
          onAppearance: (_) {},
          onLogToFile: (_) {},
          onSyncNow: () => synced++,
        ),
      ),
    );

    expect(find.text('当前连接信息不足。'), findsOneWidget);
    // 已有数据照常显示。
    expect(find.text('4231'), findsOneWidget);
    expect(find.text('USB 在线'), findsOneWidget);
    // 手机设置缺失时「重建索引」不可点。
    final rebuild = tester.widget<VfButton>(
      find.byKey(const ValueKey('settings-rebuild-index')),
    );
    expect(rebuild.onPressed, isNull);
    // 「立即同步」只要连着就能点。
    final sync = tester.widget<VfButton>(
      find.byKey(const ValueKey('settings-sync-now')),
    );
    expect(sync.onPressed, isNotNull);
    await tester.tap(find.byKey(const ValueKey('settings-sync-now')));
    expect(synced, 1);
  });

  testWidgets('没连手机时三个开关行不显示，提示换一句', (tester) async {
    await tester.pumpWidget(
      _host(
        SettingsPage(
          state: const SettingsPageState(
            appearance: ThemeMode.dark,
            logToFile: false,
            logPath: '/tmp/viewfile.log',
            phoneConnected: false,
          ),
          onAppearance: (_) {},
          onLogToFile: (_) {},
        ),
      ),
    );
    expect(find.text('当前没有连接手机。'), findsOneWidget);
    expect(find.text('深度索引'), findsNothing);
    final sync = tester.widget<VfButton>(
      find.byKey(const ValueKey('settings-sync-now')),
    );
    expect(sync.onPressed, isNull);
  });
}
