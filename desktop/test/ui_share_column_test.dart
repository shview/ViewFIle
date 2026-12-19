import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';
import 'package:viewfile_desktop/ui/design.dart';

class _Store extends DesktopSnapshotStore {
  _Store(this.snapshot) : super(directory: '.');
  final DesktopSnapshot snapshot;
  @override
  Future<List<DesktopSnapshotSummary>> list() async => [snapshot.summary];
  @override
  Future<DesktopSnapshot> open(
    String path, {
    SnapshotCancellation? cancellation,
  }) async => snapshot;
  @override
  Future<List<DesktopBookmark>> loadBookmarks() async => [];
  @override
  Future<String?> loadAppearance() async => 'light';
}

class _Adb extends DesktopAdb {
  @override
  Future<List<DesktopDevice>> devices() async => [];
}

int _mb(double value) => (value * 1024 * 1024).round();

class _Index extends DesktopIndex {
  _Index()
    : super('share', 1, {
        1: const DesktopEntry(1, 0, '下载', true, 0, 50),
        2: const DesktopEntry(2, 1, '照片', true, 0, 40),
        3: DesktopEntry(3, 2, 'a.jpg', false, _mb(1), 30),
        4: DesktopEntry(4, 2, 'b.jpg', false, _mb(2), 20),
        5: DesktopEntry(5, 1, '说明.txt', false, _mb(4), 10),
      });
}

Future<void> _open(WidgetTester tester, _Index index) async {
  await tester.pumpWidget(
    ViewFileApp(
      adb: _Adb(),
      store: _Store(
        DesktopSnapshot(
          DesktopSnapshotSummary(
            path: 'share',
            name: '占比夹具',
            serial: 'share',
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
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pumpAndSettle();
}

void main() {
  test('shareLabel formats percentages and keeps unknown values explicit', () {
    expect(shareLabel(null), '—');
    expect(shareLabel(0), '0.0%');
    expect(shareLabel(1), '100.0%');
    expect(shareLabel(0.2393), '23.9%');
    expect(shareLabel(0.285), '28.5%');
    // 四舍五入到 1 位小数，不截断。
    expect(shareLabel(0.2851), '28.5%');
    expect(shareLabel(0.2859), '28.6%');
    expect(percentLabel(0.999), '99.9%');
  });

  testWidgets('the tree shows the percentage next to the track', (tester) async {
    await _open(tester, _Index());
    await tester.tap(find.byTooltip('展开（→）'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    // 下载 合计 7 MB：说明.txt 4 MB → 57.1%（文件用自身大小，不依赖目录统计）。
    expect(find.text('57.1%'), findsOneWidget);
    // 排版回归：占比数字给的是固定宽度、不省略（之前是 Flexible + ellipsis，窄列时显示成「100...」）。
    final label = tester.widget<Text>(find.text('57.1%'));
    expect(label.overflow, TextOverflow.clip);
    expect(tester.getSize(find.text('57.1%')).width, greaterThan(40));
    expect(find.textContaining('%'), findsWidgets);

    await tester.tap(find.byTooltip('展开（→）'));
    await tester.pumpAndSettle();
    expect(find.text('a.jpg'), findsOneWidget);
    expect(find.text('b.jpg'), findsOneWidget);

    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
