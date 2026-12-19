import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/ui/design.dart';
import 'package:viewfile_desktop/ui/preview_pane.dart';

/// 1×1 的透明 PNG：用来验证「图片预览把下载文件交给 Image」这条路径。
final _png = <int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
];

const _device = DesktopDevice('serial', 'Pixel', 'device');

class _FakeAdb extends DesktopAdb {
  String text = '';
  Object? textError;
  Completer<String>? pending;

  int reads = 0;
  int pulls = 0;
  final readPaths = <String>[];
  final pullPaths = <String>[];

  @override
  Future<String> readHeadText(
    DesktopDevice device,
    String path,
    int maxBytes, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    reads++;
    readPaths.add(path);
    if (textError != null) throw textError!;
    final waiting = pending;
    if (waiting != null) return waiting.future;
    return text;
  }

  @override
  Future<void> pull(
    DesktopDevice device,
    String path,
    String localDirectory, {
    required bool directory,
    int bytes = 0,
  }) async {
    pulls++;
    pullPaths.add(path);
    final name = path.substring(path.lastIndexOf('/') + 1);
    File('$localDirectory/$name').writeAsBytesSync(_png);
  }
}

/// 与详情窗格里那块预览同宽，方便检查换行与截断。
Widget _host({
  required DesktopAdb adb,
  required String path,
  required String name,
  int size = 1000,
  int mtime = 5,
}) {
  return MaterialApp(
    theme: viewFileTheme(dark: true),
    home: Scaffold(
      body: SizedBox(
        width: 280,
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(14),
          child: PreviewSection(
            adb: adb,
            device: _device,
            path: path,
            name: name,
            size: size,
            mtimeMs: mtime,
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(resetPreviewCacheForTest);
  tearDown(resetPreviewCacheForTest);

  testWidgets('a text file shows numbered lines and stops at 200', (
    tester,
  ) async {
    final adb = _FakeAdb()
      ..text = [for (var i = 1; i <= 260; i++) 'line-$i'].join('\n');
    await tester.pumpWidget(
      _host(adb: adb, path: '/Download/app.log', name: 'app.log', size: 4000),
    );
    await tester.pumpAndSettle();
    expect(find.text('line-1'), findsOneWidget);
    expect(find.text('line-200'), findsOneWidget);
    expect(find.text('line-201'), findsNothing);
    expect(find.textContaining('只显示前 200 行'), findsOneWidget);
    expect(adb.reads, 1);
  });

  testWidgets('a long line is clamped instead of widening the pane', (
    tester,
  ) async {
    final adb = _FakeAdb()..text = 'x' * 400;
    await tester.pumpWidget(
      _host(adb: adb, path: '/Download/long.txt', name: 'long.txt'),
    );
    await tester.pumpAndSettle();
    expect(find.text('${'x' * PreviewRules.textMaxLineChars}…'), findsOneWidget);
  });

  testWidgets('an oversized text file is refused without reading it', (
    tester,
  ) async {
    final adb = _FakeAdb();
    await tester.pumpWidget(
      _host(
        adb: adb,
        path: '/Download/big.log',
        name: 'big.log',
        size: PreviewRules.textLimitBytes + 1,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('文本文件过大'), findsOneWidget);
    expect(adb.reads, 0);
  });

  testWidgets('an image is downloaded once and handed to Image', (
    tester,
  ) async {
    final adb = _FakeAdb();
    await tester.pumpWidget(
      _host(adb: adb, path: '/storage/emulated/0/DCIM/shot.png', name: 'shot.png', size: 1200),
    );
    await tester.pumpAndSettle();
    expect(adb.pulls, 1);
    expect(find.byKey(const ValueKey('preview-image')), findsOneWidget);
    final cached = PreviewCache.shared.image(
      PreviewCache.key('/storage/emulated/0/DCIM/shot.png', 1200, 5),
    );
    expect(cached, isNotNull);
    expect(cached!.existsSync(), isTrue);
  });

  testWidgets('switching selection drops the late answer of the old one', (
    tester,
  ) async {
    final pending = Completer<String>();
    final adb = _FakeAdb()..pending = pending;
    await tester.pumpWidget(
      _host(adb: adb, path: '/Download/slow.log', name: 'slow.log'),
    );
    await tester.pump();
    expect(find.textContaining('正在读取'), findsOneWidget);

    // 换一个文件：元素复用，靠 didUpdateWidget 重新加载。
    adb
      ..pending = null
      ..text = 'fast content';
    await tester.pumpWidget(
      _host(adb: adb, path: '/Download/fast.log', name: 'fast.log', size: 1001),
    );
    await tester.pumpAndSettle();
    expect(find.text('fast content'), findsOneWidget);

    // 老的那份现在才回来，不应该再显示。
    pending.complete('slow content');
    await tester.pumpAndSettle();
    expect(find.text('slow content'), findsNothing);
  });

  testWidgets('the same file is not read twice', (tester) async {
    final adb = _FakeAdb()..text = 'cached';
    await tester.pumpWidget(
      _host(adb: adb, path: '/Download/a.txt', name: 'a.txt'),
    );
    await tester.pumpAndSettle();
    expect(adb.reads, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      _host(adb: adb, path: '/Download/a.txt', name: 'a.txt'),
    );
    await tester.pumpAndSettle();
    expect(adb.reads, 1);
    expect(find.text('cached'), findsOneWidget);
  });

  testWidgets('an unsupported type says so instead of reading', (tester) async {
    final adb = _FakeAdb();
    await tester.pumpWidget(
      _host(adb: adb, path: '/Download/movie.mp4', name: 'movie.mp4'),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('不预览'), findsOneWidget);
    expect(adb.reads, 0);
    expect(adb.pulls, 0);
  });

  testWidgets('a failed read reports the reason instead of blank space', (
    tester,
  ) async {
    final adb = _FakeAdb()..textError = StateError('权限不足。');
    await tester.pumpWidget(
      _host(adb: adb, path: '/data/data/x/files/y.log', name: 'y.log'),
    );
    await tester.pumpAndSettle();
    expect(find.text('权限不足。'), findsOneWidget);
  });
}
