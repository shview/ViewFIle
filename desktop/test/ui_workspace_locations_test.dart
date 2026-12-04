import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/locations.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/ui/csv_export_dialog.dart';
import 'package:viewfile_desktop/ui/design.dart';
import 'package:viewfile_desktop/ui/file_workspace.dart';
import 'package:viewfile_desktop/ui/kit.dart';

final _address = find.byKey(const ValueKey('desktop-path-editor'));

class _Index extends DesktopIndex {
  _Index({int offset = 0, bool many = false})
    : super('example', 1, {
        offset + 1: DesktopEntry(offset + 1, 0, '相册', true, 0, 5),
        offset + 2: DesktopEntry(offset + 2, offset + 1, '旅行', true, 0, 5),
        offset + 3: DesktopEntry(
          offset + 3,
          offset + 2,
          '照片.jpg',
          false,
          10,
          5,
        ),
        if (many)
          for (var i = 10; i < 240; i++)
            i: DesktopEntry(i, 0, 'photo-$i.jpg', false, 10, 5),
        if (many) 500: const DesktopEntry(500, 0, 'excluded.txt', false, 10, 5),
      });

  DesktopSearch? lastRequest;

  @override
  Future<DesktopSearchResult> searchPage(
    DesktopSearch request, {
    int offset = 0,
    int limit = 300,
  }) async {
    lastRequest = request;
    final rows =
        (request.recursive ? entries.values : childrenOf(request.folderId))
            .where((row) => row.name.contains(request.query))
            .toList();
    return DesktopSearchResult(
      total: rows.length,
      offset: offset,
      rows: rows.skip(offset).take(limit).toList(),
    );
  }
}

class _Store extends DesktopSnapshotStore {
  _Store(String directory) : super(directory: directory);

  @override
  Future<List<DesktopBookmark>> loadBookmarks() async => [];
}

class _Workspace {
  _Workspace(String directory, {bool many = false})
    : store = _Store(directory),
      state = ValueNotifier((
        ('phone-a', 'first'),
        'phone-a',
        _Index(many: many),
        0,
      ));

  final DesktopSnapshotStore store;
  final ValueNotifier<(Object, String, _Index, int)> state;
  final pinRequest = ValueNotifier<(int, String?)>((0, null));
  final pinReports = <List<String>>[];
  int? analyzed;
  int get folder => state.value.$4;

  void source(Object key, String serial, _Index index) {
    state.value = (key, serial, index, 0);
  }

  Widget get widget => MaterialApp(
    theme: viewFileTheme(dark: true),
    home: Scaffold(
      body: ListenableBuilder(
        listenable: Listenable.merge([state, pinRequest]),
        builder: (context, _) {
          final value = state.value;
          return FileWorkspace(
            index: value.$3,
            source: value.$1,
            locationSerial: value.$2,
            revision: value.$3.contentRevision,
            folder: value.$4,
            adb: DesktopAdb(),
            device: null,
            store: store,
            onFolderChanged: (id) =>
                state.value = (value.$1, value.$2, value.$3, id),
            onSpace: (id) => analyzed = id,
            onChanged: () {},
            onPinnedPathsChanged: pinReports.add,
            pinnedPathRequest: pinRequest.value.$1,
            requestedPinnedPath: pinRequest.value.$2,
          );
        },
      ),
    ),
  );
}

Future<Directory> _scratch(WidgetTester tester) async {
  final path = (await tester.runAsync(
    () => Directory.systemTemp.createTemp('viewfile-location-'),
  ))!;
  addTearDown(() => path.delete(recursive: true));
  return path;
}

Future<void> _shortcut(
  WidgetTester tester,
  LogicalKeyboardKey modifier,
  LogicalKeyboardKey key,
) async {
  await tester.sendKeyDownEvent(modifier);
  await tester.sendKeyEvent(key);
  await tester.sendKeyUpEvent(modifier);
  await tester.pumpAndSettle();
}

Future<void> _enterPath(WidgetTester tester, String path) async {
  await _shortcut(
    tester,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.keyL,
  );
  await tester.enterText(_address, path);
  await tester.testTextInput.receiveAction(TextInputAction.go);
  await tester.pumpAndSettle();
}

Future<void> _pumpUntil(
  WidgetTester tester,
  Future<bool> Function() ready,
) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    await tester.pump(const Duration(milliseconds: 16));
    final done = await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 8));
      return ready();
    });
    if (done == null) fail('The I/O readiness check failed.');
    if (done == true) return;
  }
  fail('Timed out waiting for file I/O.');
}

void main() {
  testWidgets(
    'address bar validates paths and tracks live history across index IDs',
    (tester) async {
      final directory = await _scratch(tester);
      final workspace = _Workspace(directory.path);
      await tester.pumpWidget(workspace.widget);
      await tester.pumpAndSettle();
      await _enterPath(tester, 'C:\\Windows');
      expect(find.text('请输入以 / 开头的 Android 绝对路径。'), findsOneWidget);
      await _enterPath(tester, '/不存在');
      expect(find.text('当前索引中找不到此路径。'), findsOneWidget);
      await _enterPath(tester, '/相册//');
      expect(workspace.folder, 1);
      await _enterPath(tester, '/相册/./旅行/照片.jpg');
      expect(workspace.folder, 2);
      await _shortcut(
        tester,
        LogicalKeyboardKey.altLeft,
        LogicalKeyboardKey.arrowLeft,
      );
      expect(workspace.folder, 1);
      await tester.tap(find.byTooltip('前进（Alt+→）'));
      await tester.pumpAndSettle();
      expect(workspace.folder, 2);

      workspace.source('offline.vfsnap', 'phone-a', _Index(offset: 10));
      await tester.pumpAndSettle();
      expect(workspace.folder, 0);
      await _enterPath(tester, '/相册');
      expect(workspace.folder, 11);
      workspace.source(('phone-a', 'second'), 'phone-a', _Index(offset: 20));
      await tester.pumpAndSettle();
      expect(workspace.folder, 22);
      await tester.tap(find.byTooltip('后退（Alt+←）'));
      await tester.pumpAndSettle();
      expect(workspace.folder, 21);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'pins persist and are shared with snapshots of only the same device',
    (tester) async {
      final directory = await _scratch(tester);
      var workspace = _Workspace(directory.path);
      await tester.pumpWidget(workspace.widget);
      await tester.pumpAndSettle();
      await _enterPath(tester, '/相册');
      await tester.tap(find.byTooltip('固定目录'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(VfMenuItem<String>, '固定当前目录'),
      );
      final store = DesktopLocationStore(directory.path);
      await _pumpUntil(
        tester,
        () async =>
            (await store.load())['device:phone-a']?.contains('/相册') == true,
      );
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());

      workspace = _Workspace(directory.path);
      workspace.source('other.vfsnap', 'phone-b', _Index());
      await tester.pumpWidget(workspace.widget);
      await tester.pumpAndSettle();
      expect(workspace.pinReports.last, isEmpty);
      await tester.tap(find.byTooltip('固定目录'));
      await tester.pumpAndSettle();
      // Another device owns no pins, so the menu offers nothing to jump to.
      expect(find.widgetWithText(VfMenuItem<String>, '/相册'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      workspace.source('same.vfsnap', 'phone-a', _Index(offset: 70));
      await tester.pumpAndSettle();
      final pinMenu = find.byWidgetPredicate(
        (widget) =>
            widget is VfMenuButton && widget.key == const ValueKey('pin-menu'),
      );
      await _pumpUntil(tester, () async {
        final menu = tester.widget<VfMenuButton>(pinMenu);
        return menu.menuChildren.whereType<VfMenuItem<String>>().any(
          (item) => item.label == '/相册',
        );
      });
      expect(workspace.pinReports.last, ['/相册']);
      expect(
        () => workspace.pinReports.last.add('/错误'),
        throwsUnsupportedError,
      );
      await tester.tap(pinMenu);
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(VfMenuItem<String>, '/相册'),
      );
      await tester.pumpAndSettle();
      expect(workspace.folder, 71);
      await tester.tap(find.byTooltip('上级目录（Alt+↑）'));
      await tester.pumpAndSettle();
      expect(workspace.folder, 0);
      await tester.enterText(
        find.descendant(
          of: find.byType(VfSearchField),
          matching: find.byType(TextField),
        ),
        '旧搜索词',
      );
      workspace.pinRequest.value = (1, '/相册');
      await tester.pumpAndSettle();
      expect(workspace.folder, 71);
      // Browsing to the pin drops the stale query instead of running it.
      expect(
        tester
            .widget<TextField>(
              find.descendant(
                of: find.byType(VfSearchField),
                matching: find.byType(TextField),
              ),
            )
            .controller!
            .text,
        isEmpty,
      );
      await tester.tap(pinMenu);
      await tester.pumpAndSettle();
      await tester.tap(
        find.widgetWithText(VfMenuItem<String>, '取消固定当前目录'),
      );
      await _pumpUntil(tester, () async => (await store.load()).isEmpty);
      await _pumpUntil(tester, () async => workspace.pinReports.last.isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('file result columns and details adapt to a narrow window', (
    tester,
  ) async {
    final directory = await _scratch(tester);
    final workspace = _Workspace(directory.path);
    tester.view.physicalSize = const Size(1160, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(workspace.widget);
    await tester.pumpAndSettle();
    expect(find.text('修改时间'), findsOneWidget);
    // The details pane starts closed and only takes space when asked for.
    expect(find.text('文件详情'), findsNothing);
    await tester.tap(find.byTooltip('详情窗格'));
    await tester.pumpAndSettle();
    expect(find.text('文件详情'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭详情'));
    await tester.pumpAndSettle();
    expect(find.text('文件详情'), findsNothing);

    tester.view.physicalSize = const Size(400, 590);
    await tester.pumpAndSettle();
    expect(find.text('修改时间'), findsNothing);
    await tester.tap(find.byTooltip('其他排序列'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(VfMenuItem<String>, '按修改时间排序'),
    );
    await tester.pumpAndSettle();
    // Sorting a browsed folder is local to the tree; no request is made.
    expect(workspace.state.value.$3.lastRequest, isNull);
    await tester.tap(find.byTooltip('其他排序列'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<VfMenuItem<String>>(
            find.widgetWithText(VfMenuItem<String>, '按修改时间排序'),
          )
          .selected,
      isTrue,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('详情窗格'));
    await tester.pumpAndSettle();
    expect(find.text('文件详情'), findsOneWidget);
    await tester.tap(find.byTooltip('关闭详情'));
    await tester.pumpAndSettle();
    expect(find.text('文件详情'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('result context menu scopes search and opens with Shift+F10', (
    tester,
  ) async {
    final directory = await _scratch(tester);
    final workspace = _Workspace(directory.path);
    await tester.pumpWidget(workspace.widget);
    await tester.pumpAndSettle();
    final search = find.descendant(
          of: find.byType(VfSearchField),
          matching: find.byType(TextField),
        );
    await tester.enterText(search, '相册');
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey(1)),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('分析空间'));
    await tester.pumpAndSettle();
    expect(workspace.analyzed, 1);
    await _shortcut(
      tester,
      LogicalKeyboardKey.shiftLeft,
      LogicalKeyboardKey.f10,
    );
    expect(find.text('打开所在目录'), findsOneWidget);
    await tester.tap(find.text('在此目录搜索'));
    await tester.pumpAndSettle();
    expect(workspace.folder, 1);
    expect(workspace.state.value.$3.lastRequest?.query, '相册');
    expect(workspace.state.value.$3.lastRequest?.folderId, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'file workspace exports the whole filtered result beyond the first page',
    (tester) async {
      final directory = await _scratch(tester);
      final workspace = _Workspace(directory.path, many: true);
      final csv = File('${directory.path}${Platform.pathSeparator}export.csv');
      const picker = MethodChannel('plugins.flutter.io/file_selector');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(picker, (call) async {
        expect(call.method, 'getSavePath');
        return csv.path;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(picker, null));
      await tester.pumpWidget(workspace.widget);
      await tester.pumpAndSettle();
      await tester.enterText(find.descendant(
          of: find.byType(VfSearchField),
          matching: find.byType(TextField),
        ), 'jpg');
      await tester.pump(const Duration(milliseconds: 180));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('导出结果为 CSV'));
      await tester.pump();
      await _pumpUntil(tester, csv.exists);
      await _pumpUntil(
        tester,
        () async => find.text('已导出 231 项').evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      final rows = (await tester.runAsync(csv.readAsLines))!;
      expect(rows, hasLength(232));
      expect(rows.any((row) => row.contains('photo-239.jpg')), isTrue);
      expect(rows.any((row) => row.contains('excluded.txt')), isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cancel export closes its dialog and signals the writer', (
    tester,
  ) async {
    final complete = Completer<void>();
    bool Function()? cancellation;
    Future<int?>? export;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => export = showCsvExportProgress(
                context,
                title: '导出搜索结果',
                write: (progress, cancelled) async {
                  cancellation = cancelled;
                  progress(1, 3);
                  await complete.future;
                  if (cancelled()) throw const DesktopCsvExportCancelled();
                  return 3;
                },
              ),
              child: const Text('开始导出'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('开始导出'));
    await tester.pumpAndSettle();
    expect(find.text('已写入 1 / 3 项'), findsOneWidget);
    await tester.tap(find.text('取消导出'));
    await tester.pumpAndSettle();
    expect(cancellation?.call(), isTrue);
    expect(find.text('导出搜索结果'), findsNothing);
    complete.complete();
    await tester.pump();
    expect(await export, isNull);
  });
}
