import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viewfile/pages/search_page.dart';
import 'package:viewfile/utils/recent_search_folders.dart';
import 'package:viewfile/utils/search_csv.dart';

const _engine = MethodChannel('viewfile/engine');
const _scan = MethodChannel('viewfile/scan');

String _day(DateTime date) => date.toIso8601String().substring(0, 10);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() => messenger.setMockMethodCallHandler(_scan, (_) async => null));
  tearDown(() {
    messenger.setMockMethodCallHandler(_scan, null);
    messenger.setMockMethodCallHandler(_engine, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test(
    'CSV protects spreadsheet text and retains the full path and byte count',
    () {
      expect(escapeSearchCsvCell('  =1+1', spreadsheetText: true), "'  =1+1");
      expect(
        escapeSearchCsvCell('@a,"b"', spreadsheetText: true),
        '"\'@a,""b"""',
      );
      expect(escapeSearchCsvCell('－1', spreadsheetText: true), "'－1");
      expect(
        escapeSearchCsvCell('ordinary.txt', spreadsheetText: true),
        'ordinary.txt',
      );
      expect(escapeSearchCsvCell('/storage/docs/=1+1'), '/storage/docs/=1+1');
      expect(escapeSearchCsvCell(1048576), '1048576');
    },
  );

  testWidgets(
    'CSV is disabled during query edits and uses the settled request',
    (tester) async {
      SharedPreferences.setMockInitialValues({'searchScope': 1});
      final pendingSearch = Completer<Map<String, int>>();
      final pendingExport = Completer<Map<String, int>>();
      final exportRequests = <Map<dynamic, dynamic>>[];
      messenger.setMockMethodCallHandler(_engine, (call) async {
        if (call.method == 'searchStart') {
          final args = call.arguments as Map;
          if (args['forExport'] == true) {
            exportRequests.add(args);
            return pendingExport.future;
          }
          if (args['query'] == 'new') return pendingSearch.future;
          return {'id': 1, 'total': 1};
        }
        if (call.method == 'closeSearchExport') return null;
        expect(call.method, 'searchPage');
        return [
          {
            'name': 'report.txt',
            'path': '/storage/emulated/0/Download/report.txt',
            'isDir': false,
            'size': 12,
            'mtime': 1,
          },
        ];
      });
      await tester.pumpWidget(
        const MaterialApp(home: SearchPage(initialQuery: 'old')),
      );
      await tester.pumpAndSettle();
      final export = find.byWidgetPredicate(
        (widget) =>
            widget is IconButton && widget.tooltip == '导出 CSV 到 Download',
      );
      bool enabled() => tester.widget<IconButton>(export).onPressed != null;
      expect(enabled(), isTrue);

      await tester.enterText(find.byType(TextField).first, 'new');
      await tester.pump();
      expect(enabled(), isFalse);
      await tester.pump(const Duration(milliseconds: 150));
      expect(enabled(), isFalse);
      expect(exportRequests, isEmpty);

      pendingSearch.complete({'id': 2, 'total': 1});
      await tester.pumpAndSettle();
      expect(enabled(), isTrue);
      await tester.tap(export);
      await tester.pump();
      expect(exportRequests.single['query'], 'new');
      await tester.enterText(find.byType(TextField).first, 'later');
      await tester.pump();
      expect(exportRequests.single['query'], 'new');
      await tester.pumpWidget(const SizedBox.shrink());
      pendingExport.complete({'id': -1, 'total': 0});
      await tester.pumpAndSettle();
    },
  );

  test(
    'recent folders deduplicate, retain newest positions, and reject archives',
    () async {
      SharedPreferences.setMockInitialValues({});
      for (var i = 0; i < 14; i++) {
        await RecentSearchFolders.remember('/storage/docs/$i');
      }
      await RecentSearchFolders.remember('/storage/docs/5');
      await RecentSearchFolders.remember('/storage/docs/example.zip!/inside');
      final recent = await RecentSearchFolders.load();
      expect(recent.length, 12);
      expect(recent.take(3), [
        '/storage/docs/5',
        '/storage/docs/13',
        '/storage/docs/12',
      ]);
      expect(recent.where((path) => path == '/storage/docs/5').length, 1);
      expect(RecentSearchFolders.parentOf('/report.txt'), '/');
      expect(RecentSearchFolders.parentOf('/'), isNull);
    },
  );

  testWidgets(
    'shortcut filters work without text and clear while retaining scope',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'searchScope': 0,
        'showHidden': true,
      });
      final queries = <Map<dynamic, dynamic>>[];
      messenger.setMockMethodCallHandler(_engine, (call) async {
        expect(call.method, 'searchStart');
        queries.add(call.arguments as Map);
        return {'id': queries.length, 'total': 0};
      });
      const dir = '/storage/emulated/0/Download';
      await tester.pumpWidget(
        const MaterialApp(home: SearchPage(initialDir: dir)),
      );
      await tester.pumpAndSettle();
      expect(queries, isEmpty);

      await tester.tap(find.widgetWithText(FilterChip, '最近 7 天'));
      await tester.pumpAndSettle();
      final now = DateTime.now();
      final start = DateTime(now.year, now.month, now.day - 6);
      expect(queries.last['query'], '>=${_day(start)} <=${_day(now)}');
      expect(queries.last['scopes'], [dir]);
      expect(
        tester
            .widget<FilterChip>(find.widgetWithText(FilterChip, '最近 7 天'))
            .selected,
        isTrue,
      );

      await tester.tap(find.widgetWithText(FilterChip, '≥100 MB'));
      await tester.pumpAndSettle();
      expect(queries.last['query'], '>=100mb >=${_day(start)} <=${_day(now)}');
      expect(
        tester
            .widget<FilterChip>(find.widgetWithText(FilterChip, '≥100 MB'))
            .selected,
        isTrue,
      );

      await tester.enterText(find.byType(TextField).first, 'report');
      await tester.pump(const Duration(milliseconds: 150));
      await tester.tap(find.text('清除筛选'));
      await tester.pumpAndSettle();
      expect(queries.last['query'], 'report');
      expect(queries.last['scopes'], [dir]);
      expect(queries.last['hideDot'], isFalse);
      expect(find.text('清除筛选'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'result parent scope becomes a recent alongside directory bookmarks',
    (tester) async {
      const parent = '/storage/emulated/0/Download';
      const resultPath = '$parent/report.txt';
      const pinned = '/storage/emulated/0/Documents';
      SharedPreferences.setMockInitialValues({
        'searchScope': 1,
        'bookmarks': [pinned],
      });
      final queries = <Map<dynamic, dynamic>>[];
      messenger.setMockMethodCallHandler(_engine, (call) async {
        if (call.method == 'searchStart') {
          queries.add(call.arguments as Map);
          return {'id': queries.length, 'total': 1};
        }
        expect(call.method, 'searchPage');
        return [
          {
            'name': 'report.txt',
            'path': resultPath,
            'isDir': false,
            'size': 12,
            'mtime': 1,
          },
        ];
      });
      final clipboard = <String>[];
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      await tester.pumpWidget(
        const MaterialApp(home: SearchPage(initialQuery: 'report')),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('结果操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制完整路径'));
      await tester.pumpAndSettle();
      expect(clipboard, [resultPath]);

      await tester.tap(find.byTooltip('结果操作'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('在所在目录搜索'));
      await tester.pumpAndSettle();
      expect(queries.last['query'], 'report');
      expect(queries.last['scopes'], [parent]);

      await tester.tap(find.widgetWithText(ActionChip, '搜索目录'));
      await tester.pumpAndSettle();
      expect(find.text('最近目录'), findsOneWidget);
      expect(find.text(parent), findsOneWidget);
      expect(find.text('收藏位置'), findsOneWidget);
      expect(find.text(pinned), findsOneWidget);
      expect(find.text('浏览目录'), findsOneWidget);
    },
  );
}
