// Visual QA: renders the real widget tree with the bundled fonts to lossless
// PNGs, so every screen can be inspected without a visible window.
//
//   flutter test tool/visual_qa/visual_qa_test.dart \
//     --dart-define=VF_VISUAL_OUT=<output directory> [--dart-define=VF_VISUAL_ONLY=name,name]
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/locations.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';
import 'package:viewfile_desktop/ui/kit.dart';

const _out = String.fromEnvironment('VF_VISUAL_OUT');
const _only = String.fromEnvironment('VF_VISUAL_ONLY');
final _boundary = GlobalKey();

class _Store extends DesktopSnapshotStore {
  // Everything stays in the scratch directory; the real profile is never read.
  _Store(this.directory, this.snapshot, this.mode)
    : super(directory: directory);
  final String directory;
  final DesktopSnapshot? snapshot;
  String mode;

  @override
  Future<List<DesktopSnapshotSummary>> list() async =>
      snapshot == null ? [] : [snapshot!.summary];

  @override
  Future<DesktopSnapshot> open(String path, {SnapshotCancellation? cancellation}) async => snapshot!;

  @override
  Future<List<DesktopBookmark>> loadBookmarks() async => const [
    DesktopBookmark(name: '今年的照片', query: 'ext:jpg >1mb', path: '/'),
  ];

  @override
  Future<String?> loadAppearance() async => mode;

  @override
  Future<void> saveAppearance(String value) async => mode = value;
}

class _Adb extends DesktopAdb {
  @override
  Future<List<DesktopDevice>> devices() async => [];
}

int _mb(double mb) => (mb * 1024 * 1024).round();
DateTime _d(int month, int day, [int hour = 9, int minute = 30]) =>
    DateTime(2026, month, day, hour, minute);

/// A small but realistically shaped phone index.
class _Fixture extends DesktopIndex {
  _Fixture() : super('fixture', 1, _rows());

  static final ids = <String, int>{};

  static Map<int, DesktopEntry> _rows() {
    final rows = <int, DesktopEntry>{};
    var next = 1;
    int dir(String name, int parent, DateTime mtime) {
      rows[next] = DesktopEntry(
        next,
        parent,
        name,
        true,
        0,
        mtime.millisecondsSinceEpoch,
      );
      ids[name] = next;
      return next++;
    }

    int file(String name, int parent, double mb, DateTime mtime) {
      rows[next] = DesktopEntry(
        next,
        parent,
        name,
        false,
        _mb(mb),
        mtime.millisecondsSinceEpoch,
      );
      ids[name] = next;
      return next++;
    }

    final dcim = dir('DCIM', 0, _d(12, 1));
    final download = dir('Download', 0, _d(12, 2, 18, 6));
    final pictures = dir('Pictures', 0, _d(11, 27));
    final documents = dir('Documents', 0, _d(12, 2, 18, 7));
    dir('Android', 0, _d(11, 28));
    dir('Movies', 0, _d(11, 21));
    dir('Music', 0, _d(10, 30));
    final tencent = dir('Tencent', 0, _d(11, 29));
    dir('归档与备份', 0, _d(10, 8));

    final camera = dir('Camera', dcim, _d(12, 1, 21, 4));
    final screenshots = dir('Screenshots', dcim, _d(11, 30));
    dir('.thumbnails', dcim, _d(12, 1));
    final wechat = dir('微信文件', download, _d(11, 27, 22, 41));
    final browser = dir('浏览器下载', download, _d(11, 26));
    dir('QQ文件', download, _d(11, 12));
    final work = dir('工作', documents, _d(12, 2, 18, 5));
    final study = dir('学习', documents, _d(10, 8));
    dir('壁纸', pictures, _d(9, 14));
    dir('MicroMsg', tencent, _d(11, 29));

    for (final (name, mb, date) in [
      ('旅行视频_东京.mp4', 1880.4, _d(11, 21, 20, 15)),
      ('年度总结.pptx', 14.8, _d(12, 2, 18, 6)),
      ('录音_11月27日.m4a', 24.2, _d(11, 27, 22, 40)),
      ('体检报告_2026.pdf', 2.35, _d(11, 30, 16, 2)),
      ('ViewFile_1.5.0.apk', 38.6, _d(12, 3, 23, 51)),
      ('家庭预算表_2026.xlsx', 0.38, _d(11, 25, 9, 12)),
      ('发票扫描件_1024.jpg', 1.12, _d(10, 24)),
      ('发票扫描件_1019.jpg', 0.96, _d(10, 19)),
      ('旧版_ViewFile_1.4.0.apk', 36.9, _d(11, 2)),
      ('安装包_备份.zip', 512.0, _d(10, 30)),
      ('Screenshot_20261128_221403.png', 3.4, _d(11, 28, 22, 14)),
      ('Screenshot_20261126_093012.png', 2.1, _d(11, 26, 9, 30)),
      ('合同_模板_v3.docx', 0.21, _d(11, 18, 14, 20)),
      ('说明.txt', 0.004, _d(11, 5)),
      ('签证照片_白底.jpg', 2.8, _d(10, 15, 10, 2)),
      ('会议录制_1103.mp4', 326.5, _d(11, 3, 15, 40)),
      (' payroll_2026-11.pdf', 0.31, _d(11, 28, 8, 0)),
    ]) {
      file(name, download, mb, date);
    }
    file('合同_签署版.pdf', wechat, 1.86, _d(11, 22, 10, 5));
    file('收到的高清原图.jpg', wechat, 8.4, _d(11, 27, 22, 41));
    file('微信语音_1024.silk', wechat, 0.42, _d(10, 24, 20, 15));
    for (var i = 0; i < 9; i++) {
      file(
        '浏览器下载_${i + 1}.apk',
        browser,
        28.4 + i * 3.2,
        _d(11, 10 + i, 12 + i, 7 * i),
      );
    }
    for (var i = 0; i < 26; i++) {
      file(
        'PXL_202611${i < 14 ? 29 : 30}_${(10 + i ~/ 6).toString().padLeft(2, '0')}${(15 + i).toString().padLeft(2, '0')}${i % 10}.jpg',
        camera,
        2.4 + (i * 37 % 43) / 11,
        _d(11, i < 14 ? 29 : 30, 10 + i ~/ 6, 15 + i),
      );
    }
    for (var i = 0; i < 7; i++) {
      file(
        'Screenshot_202611${27 + i ~/ 3}_20$i${i % 60}.png',
        screenshots,
        1.4 + i * 0.3,
        _d(11, 27 + i ~/ 3, 20, i),
      );
    }
    for (final (name, mb, date) in [
      ('简历_2026版.pdf', 0.42, _d(12, 2, 18, 7)),
      ('会议纪要_1202.docx', 0.08, _d(12, 2, 11, 20)),
      ('项目计划.md', 0.012, _d(11, 29, 17, 45)),
      ('Q4 复盘.pptx', 22.6, _d(11, 30, 19, 2)),
      ('报销单_11月.xlsx', 0.19, _d(11, 26)),
      ('客户名单.xlsx', 0.54, _d(11, 20, 16, 44)),
      ('产品需求文档_v7.docx', 1.24, _d(11, 18, 14, 20)),
      ('设计稿_首页.fig', 18.7, _d(11, 12, 10, 30)),
    ]) {
      file(name, work, mb, date);
    }
    for (final (name, mb, date) in [
      ('线性代数讲义.pdf', 6.8, _d(10, 8)),
      ('英语听力_第12单元.mp3', 42.2, _d(10, 20, 21, 5)),
      ('课堂笔记_1024.pdf', 1.13, _d(10, 24)),
      ('毕业论文_初稿.docx', 0.86, _d(11, 11)),
    ]) {
      file(name, study, mb, date);
    }
    for (var i = 0; i < 5; i++) {
      file(
        '微信图片_2026112${7 + i}1430${i % 60}.jpg',
        pictures,
        1.4 + i * 0.3,
        _d(11, 27 + i, 14, 30),
      );
    }
    return rows;
  }

  @override
  Future<DesktopSearchResult> searchPage(
    DesktopSearch request, {
    int offset = 0,
    int limit = 300,
  }) async {
    final query = request.query.trim().toLowerCase();
    final hits =
        entries.values
            .where((entry) => entry.id != 0)
            .where((entry) => !entry.name.startsWith('.'))
            .where(
              (entry) =>
                  query.isEmpty || entry.name.toLowerCase().contains(query),
            )
            .toList()
          ..sort(
            (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
          );
    return DesktopSearchResult(
      total: hits.length,
      offset: offset,
      rows: hits.skip(offset).take(limit).toList(),
    );
  }
}

Future<void> _loadFonts() async {
  for (final (family, files) in [
    (
      'Inter',
      [
        'Inter-Regular.ttf',
        'Inter-Medium.ttf',
        'Inter-SemiBold.ttf',
        'Inter-Bold.ttf',
      ],
    ),
    ('Noto Sans SC', ['NotoSansSC-VF.ttf']),
  ]) {
    final loader = FontLoader(family);
    for (final file in files) {
      loader.addFont(rootBundle.load('assets/fonts/$file'));
    }
    await loader.load();
  }
  // Icons come from the SDK; the test harness does not load them on its own.
  final root = Platform.environment['FLUTTER_ROOT'];
  final icons = File(
    '$root/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (root == null || !icons.existsSync()) {
    throw StateError('Material icon font not found; run through flutter test.');
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync()))))
      .load();
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 30; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 15)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pumpAndSettle();
}

Future<void> _size(WidgetTester tester, double width, double height) async {
  tester.view.devicePixelRatio = 1.25;
  tester.view.physicalSize = Size(width * 1.25, height * 1.25);
  await tester.pump();
}

Future<void> _shoot(WidgetTester tester, String name) async {
  if (_only.isNotEmpty && !_only.split(',').contains(name)) return;
  final render =
      _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await render.toImage(pixelRatio: 1.25);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('$_out/$name.png');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
    image.dispose();
  });
  // ignore: avoid_print
  print('rendered $name');
}

// A nullables-aware key would not match the rows' ValueKey<int>.
Finder _row(String name) => find.byKey(ValueKey(_Fixture.ids[name]!));
Finder _field() => find.descendant(
  of: find.byType(VfSearchField),
  matching: find.byType(TextField),
);

Future<void> _click(WidgetTester tester, Finder finder) async {
  await tester.tap(finder);
  await tester.pump(const Duration(milliseconds: 80));
}

Future<void> _openFolder(WidgetTester tester, String name) async {
  await _click(
    tester,
    find.descendant(of: _row(name), matching: find.text(name)),
  );
  await _click(
    tester,
    find.descendant(of: _row(name), matching: find.text(name)),
  );
  await _settle(tester);
}

Finder _expander(String name) =>
    find.descendant(of: _row(name), matching: find.byTooltip('展开（→）'));

Future<void> _expand(WidgetTester tester, String name) async {
  await _click(tester, _expander(name));
  await _settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  assert(_out.isNotEmpty, 'Pass --dart-define=VF_VISUAL_OUT=<directory>');
  debugDisableShadows = false;

  setUpAll(_loadFonts);

  testWidgets('visual scenarios', (tester) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final directory = Directory.systemTemp
        .createTempSync('viewfile-visual-')
        .path;
    await tester.runAsync(() async {
      final store = DesktopLocationStore(directory);
      await store.setPinned('device:VIEWFILE-UX-FIXTURE', '/Download', true);
      await store.setPinned('device:VIEWFILE-UX-FIXTURE', '/DCIM', true);
    });
    final index = _Fixture();
    final snapshot = DesktopSnapshot(
      DesktopSnapshotSummary(
        path: 'visual-fixture',
        name: '视觉验收样本-2026-12-02 00.37.vfsnap',
        serial: 'VIEWFILE-UX-FIXTURE',
        model: 'Pixel 7',
        created: _d(12, 2, 0, 37),
        entries: index.length - 1,
        bytes: 2629744001,
      ),
      index,
    );

    for (final mode in ['light', 'dark']) {
      final store = _Store(directory, snapshot, mode);
      await tester.pumpWidget(
        RepaintBoundary(
          key: _boundary,
          child: ViewFileApp(adb: _Adb(), store: store),
        ),
      );
      await _size(tester, 1280, 820);
      await _settle(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await _settle(tester);

      await _shoot(tester, 'browse-root-$mode');
      await _openFolder(tester, 'Download');
      await _shoot(tester, 'browse-download-$mode');
      await _expand(tester, '微信文件');
      await _shoot(tester, 'browse-download-open-$mode');
      // Back to the root, then open the photo folders in place.
      await _click(tester, find.byTooltip('上级目录（Alt+↑）'));
      await _settle(tester);
      await _expand(tester, 'DCIM');
      await _expand(tester, 'Camera');
      await _shoot(tester, 'browse-tree-$mode');
      // A sidebar pin jumps straight into a folder.
      await _click(
        tester,
        find.byKey(const ValueKey('pinned-location:/Download')),
      );
      await _settle(tester);

      await tester.enterText(_field(), '报告');
      await _settle(tester);
      await _click(tester, find.text('体检报告_2026.pdf'));
      await _settle(tester);
      await _shoot(tester, 'search-selected-$mode');

      await tester.enterText(_field(), '2026');
      await _settle(tester);
      final boxes = find.byType(VfCheckbox);
      await _click(tester, boxes.at(2));
      await _click(tester, boxes.at(3));
      await _click(tester, boxes.at(4));
      await _settle(tester);
      await _shoot(tester, 'search-multi-$mode');

      await _click(tester, find.text('筛选'));
      await _settle(tester);
      await _shoot(tester, 'filters-$mode');
      await _click(tester, find.text('筛选'));
      await _settle(tester);

      await _click(tester, find.byTooltip('清空搜索'));
      await _settle(tester);
      await _click(tester, find.byTooltip('详情窗格'));
      await _click(tester, find.text('旅行视频_东京.mp4'));
      await _settle(tester);
      await _shoot(tester, 'details-$mode');
      await _click(tester, find.byTooltip('详情窗格'));
      await _settle(tester);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settle(tester);
      await _shoot(tester, 'quick-actions-$mode');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);

      await _size(tester, 880, 608);
      await _settle(tester);
      await _shoot(tester, 'narrow-$mode');
      await _size(tester, 1280, 820);
      await _settle(tester);

      await _click(tester, find.byKey(const ValueKey('workspace-0')));
      await _settle(tester);
      await _shoot(tester, 'space-$mode');
      await _click(tester, find.byKey(const ValueKey('workspace-2')));
      await _settle(tester);
      await _shoot(tester, 'snapshots-$mode');
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester);
    }

    // First run: neither a phone nor a snapshot.
    await tester.pumpWidget(
      RepaintBoundary(
        key: _boundary,
        child: ViewFileApp(
          adb: _Adb(),
          store: _Store(directory, null, 'light'),
        ),
      ),
    );
    await _size(tester, 1280, 820);
    await _settle(tester);
    await _shoot(tester, 'nodata-light');
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
    // Shadows were switched back on above; the binding checks this variable
    // before it runs the tearDown callbacks, so put its value back here.
    debugDisableShadows = true;
  });
}
