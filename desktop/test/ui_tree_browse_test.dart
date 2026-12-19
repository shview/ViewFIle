import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';
import 'package:viewfile_desktop/ui/design.dart';
import 'package:viewfile_desktop/ui/kit.dart';

class _Store extends DesktopSnapshotStore {
  _Store(this.snapshot) : super(directory: '.');
  final DesktopSnapshot snapshot;
  String mode = 'light';
  @override
  Future<List<DesktopSnapshotSummary>> list() async => [snapshot.summary];
  @override
  Future<DesktopSnapshot> open(String path, {SnapshotCancellation? cancellation}) async => snapshot;
  @override
  Future<List<DesktopBookmark>> loadBookmarks() async => [];
  @override
  Future<String?> loadAppearance() async => mode;
  @override
  Future<void> saveAppearance(String value) async => mode = value;
}

class _Adb extends DesktopAdb {
  @override
  Future<List<DesktopDevice>> devices() async => [];
}

int _mb(double value) => (value * 1024 * 1024).round();

class _Index extends DesktopIndex {
  _Index()
    : super('tree', 1, {
        1: const DesktopEntry(1, 0, '下载', true, 0, 50),
        2: const DesktopEntry(2, 1, '照片', true, 0, 40),
        3: DesktopEntry(3, 2, 'a.jpg', false, _mb(1), 30),
        4: DesktopEntry(4, 2, 'b.jpg', false, _mb(2), 20),
        5: DesktopEntry(5, 1, '说明.txt', false, _mb(4), 10),
        6: const DesktopEntry(6, 0, '空目录', true, 0, 5),
        7: DesktopEntry(7, 0, 'c.jpg', false, _mb(8), 60),
        8: const DesktopEntry(8, 1, '.隐藏', true, 0, 1),
      });

  final requests = <DesktopSearch>[];
  @override
  Future<DesktopSearchResult> searchPage(
    DesktopSearch request, {
    int offset = 0,
    int limit = 300,
  }) async {
    requests.add(request);
    return DesktopSearchResult(total: 1, offset: offset, rows: [entries[7]!]);
  }
}

String _size(int bytes) => bytesLabel(bytes);

Future<void> _open(WidgetTester tester, _Index index) async {
  await tester.pumpWidget(
    ViewFileApp(
      adb: _Adb(),
      store: _Store(
        DesktopSnapshot(
          DesktopSnapshotSummary(
            path: 'tree',
            name: '树形夹具',
            serial: 'tree',
            model: '测试设备',
            created: DateTime(2026),
            entries: index.length,
            bytes: _mb(15),
          ),
          index,
        ),
      ),
    ),
  );
  for (var i = 0; i < 80 && find.text('下载').evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  await tester.pumpAndSettle();
  // Folder totals arrive a moment after the rows.
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('folders expand in place and show their totals', (tester) async {
    final index = _Index();
    await _open(tester, index);
    // No query, so nothing goes through the search worker.
    expect(index.requests, isEmpty);
    // Direct children only, folders first, hidden entries left out.
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('空目录'), findsOneWidget);
    expect(find.text('c.jpg'), findsOneWidget);
    expect(find.text('a.jpg'), findsNothing);
    expect(find.text('.隐藏'), findsNothing);
    // Folders report their recursive size; an empty folder shows no expander.
    expect(find.text(_size(_mb(7))), findsOneWidget);
    expect(find.text('0 B'), findsOneWidget);
    expect(find.byTooltip('展开（→）'), findsOneWidget);

    await tester.tap(find.byTooltip('展开（→）'));
    await tester.pumpAndSettle();
    expect(find.text('照片'), findsOneWidget);
    expect(find.text('说明.txt'), findsOneWidget);
    expect(find.byTooltip('展开（→）'), findsOneWidget);
    expect(find.byTooltip('折叠（←）'), findsOneWidget);

    // The expanded folder keeps its own expansion when folded from above.
    await tester.tap(find.byTooltip('展开（→）'));
    await tester.pumpAndSettle();
    expect(find.text('a.jpg'), findsOneWidget);
    await tester.tap(find.byTooltip('折叠（←）').first);
    await tester.pumpAndSettle();
    expect(find.text('照片'), findsNothing);
    expect(find.text('a.jpg'), findsNothing);
    await tester.tap(find.byTooltip('展开（→）'));
    await tester.pumpAndSettle();
    expect(find.text('a.jpg'), findsOneWidget);

    // Left folds the focused folder, right unfolds it again.
    await tester.tap(find.text('下载'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pumpAndSettle();
    expect(find.text('照片'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await tester.pumpAndSettle();
    expect(find.text('照片'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a query swaps the tree for flat hits with their path', (
    tester,
  ) async {
    final index = _Index();
    await _open(tester, index);
    await tester.tap(find.byTooltip('展开（→）'));
    await tester.pumpAndSettle();
    final search = find.descendant(
      of: find.byType(VfSearchField),
      matching: find.byType(TextField),
    );
    await tester.enterText(search, 'jpg');
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pumpAndSettle();
    expect(index.requests.last.query, 'jpg');
    expect(find.byTooltip('折叠（←）'), findsNothing);
    expect(find.text('下载'), findsNothing);

    // Clearing the query brings the tree back with its expansion intact.
    await tester.tap(find.byTooltip('清空搜索'));
    await tester.pumpAndSettle();
    expect(find.text('下载'), findsOneWidget);
    expect(find.text('说明.txt'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('messages appear in the shell, which has no Scaffold', (
    tester,
  ) async {
    final index = _Index();
    await _open(tester, index);
    expect(find.byType(Scaffold), findsNothing);
    // The clipboard is a platform call; answer it so the message is posted.
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add(
            (call.arguments as Map<Object?, Object?>)['text']! as String,
          );
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.tap(find.text('c.jpg'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('复制路径'));
    await tester.pumpAndSettle();
    expect(copied, ['/c.jpg']);
    expect(find.text('已复制路径'), findsOneWidget);
    // The message goes away on its own.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('已复制路径'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
