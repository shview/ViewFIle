import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/ui/design.dart';
import 'package:viewfile_desktop/ui/space_map.dart';
import 'package:viewfile_desktop/ui/space_workspace.dart';

void main() {
  test('treemap keeps the area of each nonempty item proportional', () {
    const a = SpaceTile(name: 'A', bytes: 50, color: teal);
    const b = SpaceTile(name: 'B', bytes: 25, color: line);
    const c = SpaceTile(name: 'C', bytes: 20, color: accent);
    const empty = SpaceTile(name: 'E', bytes: 0, color: secondary);
    const small = SpaceTile(name: 'D', bytes: 5, color: ink);
    final result = layoutSpaceTiles([
      a,
      b,
      c,
      small,
      empty,
    ], const Rect.fromLTWH(0, 0, 400, 100));
    expect(result.length, 4);
    for (final (rect, tile) in result) {
      expect(rect.width * rect.height, closeTo(400 * tile.bytes, 1e-7));
    }
  });

  testWidgets('space tree and map share folder selection at 960×650', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final index = DesktopIndex('view-test', 1, {
      1: const DesktopEntry(1, 0, '内部存储', true, 0, 0),
      2: const DesktopEntry(2, 1, '下载', true, 0, 0),
      3: const DesktopEntry(3, 1, '相册', true, 0, 0),
      4: const DesktopEntry(4, 1, '目录内文件', false, 2048, 0),
      5: const DesktopEntry(5, 2, '报告', false, 6144, 0),
      6: const DesktopEntry(6, 3, '图片', false, 4096, 0),
    });
    final opened = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: viewFileTheme(),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: SpaceWorkspace(
              index: index,
              epoch: index.epoch,
              revision: index.revision,
              initialFolder: 1,
              onBrowse: opened.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('递归大小'), findsOneWidget);
    expect(find.text('直接大小'), findsOneWidget);
    expect(find.text('父目录大小'), findsOneWidget);
    expect(find.text('父目录占比'), findsOneWidget);
    expect(find.text('50.0%'), findsWidgets);
    final mapFolder = find.descendant(
      of: find.byType(SpaceMap),
      matching: find.text('下载'),
    );
    expect(mapFolder, findsOneWidget);
    await tester.tap(mapFolder);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: find.byType(SpaceMap), matching: find.text('本级文件')),
      findsOneWidget,
    );
    await tester.tap(find.text('浏览文件'));
    expect(opened, [2]);

    await tester.tap(find.byTooltip('返回上级目录'));
    await tester.pumpAndSettle();
    expect(mapFolder, findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
