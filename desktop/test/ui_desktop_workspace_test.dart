import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/locations.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';
import 'package:viewfile_desktop/ui/design.dart';
import 'package:viewfile_desktop/ui/file_workspace.dart';
import 'package:viewfile_desktop/ui/kit.dart';

class _Store extends DesktopSnapshotStore {
  _Store([String directory = '.']) : super(directory: directory);
  String mode = 'dark';
  @override
  Future<List<DesktopSnapshotSummary>> list() async => [];
  @override
  Future<List<DesktopBookmark>> loadBookmarks() async => [];
  @override
  Future<String?> loadAppearance() async => mode;
  @override
  Future<void> saveAppearance(String value) async => mode = value;
}

class _SnapshotStore extends _Store {
  _SnapshotStore(super.directory, this.snapshot);

  final DesktopSnapshot snapshot;

  @override
  Future<List<DesktopSnapshotSummary>> list() async => [snapshot.summary];

  @override
  Future<DesktopSnapshot> open(String path, {SnapshotCancellation? cancellation}) async => snapshot;
}

class _Adb extends DesktopAdb {
  @override
  Future<List<DesktopDevice>> devices() async => [];
}

class _PendingDiscovery extends DesktopAdb {
  final first = Completer<List<DesktopDevice>>();
  var calls = 0;

  @override
  Future<List<DesktopDevice>> devices() async {
    calls++;
    return calls == 1 ? first.future : [];
  }
}

class _Index extends DesktopIndex {
  _Index()
    : super('fixture', 1, {
        1: const DesktopEntry(1, 0, '示例图像.jpg', false, 5 * 1024 * 1024, 1),
        2: const DesktopEntry(2, 0, '下载', true, 0, 1),
      });

  final requests = <(DesktopSearch, int)>[];

  @override
  Future<DesktopSearchResult> searchPage(
    DesktopSearch request, {
    int offset = 0,
    int limit = 300,
  }) async {
    requests.add((request, limit));
    return DesktopSearchResult(total: 1, offset: offset, rows: [entries[1]!]);
  }
}

void main() {
  testWidgets('manual refresh queues discovery behind an active cycle', (
    tester,
  ) async {
    final adb = _PendingDiscovery();
    await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
    expect(adb.calls, 1);
    await tester.tap(find.byTooltip('刷新'));
    expect(adb.calls, 1);
    adb.first.complete([]);
    await tester.pump();
    await tester.pump(Duration.zero);
    expect(adb.calls, 2);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('desktop theme restores and saves via appearance menu', (
    tester,
  ) async {
    final store = _Store();
    await tester.pumpWidget(ViewFileApp(adb: _Adb(), store: store));
    await tester.pumpAndSettle();
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.dark,
    );
    final sidebar = find.byKey(const ValueKey('workspace-sidebar'));
    final snapshots = find.byKey(const ValueKey('workspace-2'));
    expect(tester.getSize(sidebar).width, 56);
    final scheme = Theme.of(tester.element(sidebar)).colorScheme;
    expect(scheme.brightness, Brightness.dark);
    await tester.tap(find.byTooltip('展开侧栏'));
    await tester.pumpAndSettle();
    expect(tester.getSize(sidebar).width, 224);
    await tester.tap(snapshots);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: snapshots,
        matching: find.byWidgetPredicate(
          (widget) => widget is Semantics && widget.properties.selected == true,
        ),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('折叠侧栏'));
    await tester.pumpAndSettle();
    expect(tester.getSize(sidebar).width, 56);
    await tester.tap(find.byTooltip('展开侧栏'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('外观：浅色'));
    await tester.pumpAndSettle();
    await tester.pumpAndSettle();
    expect(store.mode, 'light');
    expect(
      tester.widget<MaterialApp>(find.byType(MaterialApp)).themeMode,
      ThemeMode.light,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('sidebar pin keeps navigation shortcuts available', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final directory = Directory.systemTemp.createTempSync(
      'viewfile-desktop-sidebar-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    await tester.runAsync(
      () => DesktopLocationStore(
        directory.path,
      ).setPinned('device:fixture', '/下载', true),
    );
    final index = _Index();
    final snapshot = DesktopSnapshot(
      DesktopSnapshotSummary(
        path: 'sidebar-fixture',
        name: '测试快照',
        serial: 'fixture',
        model: '测试设备',
        created: DateTime(2026),
        entries: index.length,
        bytes: 0,
      ),
      index,
    );
    final pin = find.byKey(const ValueKey('pinned-location:/下载'));
    await tester.pumpWidget(
      ViewFileApp(adb: _Adb(), store: _SnapshotStore(directory.path, snapshot)),
    );
    for (var i = 0; i < 80 && pin.evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(pin, findsOneWidget);
    await tester.tap(pin);
    await tester.pumpAndSettle();
    // Browsing is drawn from the index directly; no search request is needed.
    expect(tester.widget<FileWorkspace>(find.byType(FileWorkspace)).folder, 2);

    final pinText = find.descendant(of: pin, matching: find.text('下载'));
    final pinFocus = Focus.of(tester.element(pinText));
    pinFocus.requestFocus();
    await tester.pump();
    expect(pinFocus.hasPrimaryFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyL);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('desktop-path-editor')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('dark 960px workspace submits text, options and paged results', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(960, 650);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final index = _Index();
    await tester.pumpWidget(
      MaterialApp(
        theme: viewFileTheme(dark: true),
        home: Scaffold(
          body: SizedBox(
            width: 740,
            height: 540,
            child: FileWorkspace(
              index: index,
              source: 'fixture',
              revision: 1,
              folder: 0,
              adb: _Adb(),
              device: null,
              store: _Store(),
              onFolderChanged: (_) {},
              onSpace: (_) {},
              onChanged: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(VfSearchField), findsOneWidget);
    await tester.tap(find.text('筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('按名称匹配'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('按路径匹配'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('区分大小写'));
    await tester.pumpAndSettle();
    final search = find.descendant(
          of: find.byType(VfSearchField),
          matching: find.byType(TextField),
        );
    await tester.enterText(search, 'ext:jpg >1mb');
    await tester.pump(const Duration(milliseconds: 180));
    await tester.pumpAndSettle();

    expect(index.requests.last.$1.query, 'ext:jpg >1mb');
    expect(index.requests.last.$1.target, 'path');
    expect(index.requests.last.$1.caseSensitive, isTrue);
    expect(index.requests.last.$2, 200);
    expect(find.text('示例图像.jpg'), findsOneWidget);
    expect(WorkspaceColors.of(tester.element(search)).isDark, isTrue);
    expect(tester.takeException(), isNull);
  });
}
