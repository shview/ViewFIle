import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';

class _Store extends DesktopSnapshotStore {
  _Store() : super(directory: '.');
  @override
  Future<List<DesktopSnapshotSummary>> list() async => [];
  @override
  Future<List<DesktopBookmark>> loadBookmarks() async => [];
  @override
  Future<String?> loadAppearance() async => 'dark';
}

class _Adb extends DesktopAdb {
  @override
  Future<List<DesktopDevice>> devices() async => [];
}

void main() {
  testWidgets('the caption bar reserves the native button strip', (tester) async {
    await tester.pumpWidget(ViewFileApp(adb: _Adb(), store: _Store()));
    await tester.pumpAndSettle();
    final app = tester.getRect(find.byType(MaterialApp));
    final caption = find.byKey(const ValueKey('window-caption'));
    expect(caption, findsOneWidget, reason: 'caption bar must be part of the shell');
    expect(tester.getSize(caption).height, 40);
    expect(tester.getRect(caption).top, app.top);
    expect(tester.getRect(caption).width, app.width);

    final close = tester.getRect(find.byTooltip('关闭'));
    final maximize = tester.getRect(find.byTooltip('最大化'));
    final minimize = tester.getRect(find.byTooltip('最小化'));
    expect(close.right, moreOrLessEquals(app.right, epsilon: 0.5));
    expect(close.left, moreOrLessEquals(app.right - 46, epsilon: 0.5));
    expect(maximize.left, moreOrLessEquals(app.right - 92, epsilon: 0.5));
    expect(minimize.left, moreOrLessEquals(app.right - 138, epsilon: 0.5));
    expect(tester.getRect(caption).height, 40);
    expect(minimize.width, 46);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
