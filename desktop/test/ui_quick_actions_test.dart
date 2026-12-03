import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';

class _NoDevices extends DesktopAdb {
  @override
  Future<List<DesktopDevice>> devices() async => const [];
}

class _AppearanceStore extends DesktopSnapshotStore {
  _AppearanceStore() : super(directory: '.');

  String appearance = 'light';

  @override
  Future<List<DesktopSnapshotSummary>> list() async => const [];

  @override
  Future<String?> loadAppearance() async => appearance;

  @override
  Future<void> saveAppearance(String value) async => appearance = value;
}

void main() {
  testWidgets('global shortcuts filter, select and execute app commands', (
    tester,
  ) async {
    final store = _AppearanceStore();
    await tester.pumpWidget(ViewFileApp(adb: _NoDevices(), store: store));
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AlertDialog, '快捷操作'), findsOneWidget);

    final search = find.widgetWithText(TextField, '搜索操作…');
    await tester.enterText(search, '主题 dark');
    await tester.pumpAndSettle();
    expect(find.text('切换深色外观'), findsOneWidget);
    expect(find.text('外观跟随系统'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(store.appearance, 'dark');
    expect(find.widgetWithText(AlertDialog, '快捷操作'), findsNothing);

    await tester.tap(find.byTooltip('快捷操作（Ctrl+K）'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('workspace-0')),
        matching: find.byWidgetPredicate(
          (widget) => widget is Semantics && widget.properties.selected == true,
        ),
      ),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
