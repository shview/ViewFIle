import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viewfile/api/engine_api.dart';
import 'package:viewfile/pages/batch_rename_page.dart';
import 'package:viewfile/pages/search_page.dart';
import 'package:viewfile/utils/index_scope_options.dart';
import 'package:viewfile/utils/search_bookmarks.dart';

const _engine = MethodChannel('viewfile/engine');
const _scan = MethodChannel('viewfile/scan');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(_engine, null);
    messenger.setMockMethodCallHandler(_scan, null);
  });

  test('persisted scope accompanies profile checks and cold builds', () async {
    SharedPreferences.setMockInitialValues({});
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(_engine, (call) async {
      calls.add(call);
      if (call.method == 'needsRescan') return true;
      return null;
    });
    const scope = IndexScopeOptions(
      sharedRoots: ['/storage/emulated/0/Download'],
      excludedDirectories: ['/storage/emulated/0/Download/cache'],
      excludedExtensions: ['tmp', 'bak'],
    );
    await EngineApi().validateIndexScope(scope);
    await scope.save();
    expect(await EngineApi().needsRescan(), isTrue);
    await EngineApi().startScan();
    expect(calls.map((call) => call.method), [
      'validateIndexScope',
      'needsRescan',
      'startScan',
    ]);
    for (final call in calls) {
      expect((call.arguments as Map)['indexScope'], scope.toChannel());
    }
  });

  testWidgets('app bookmark restores the native search configuration', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    const path = '/storage/emulated/0/Android/data/example';
    await tester.runAsync(() async {
      await SearchBookmarks.save([
        const SearchBookmark(
          name: 'Saved scope',
          query: 'Report',
          appScope: {
            'pkg': 'example',
            'label': 'Example',
            'dirs': [path],
          },
          category: 'doc',
          caseSensitive: true,
          showHidden: true,
          sizeMin: '5',
          sizeMax: '20',
          dateFrom: '2026-10-01',
          dateTo: '2026-10-31',
          sortKey: 'size',
          sortDesc: true,
        ),
      ]);
    });
    messenger.setMockMethodCallHandler(_scan, (_) async => null);
    final queries = <Map<dynamic, dynamic>>[];
    messenger.setMockMethodCallHandler(_engine, (call) async {
      if (call.method == 'searchStart') {
        queries.add(call.arguments as Map);
        return {'id': queries.length, 'total': 0};
      }
      throw StateError(call.method);
    });
    await tester.pumpWidget(
      const MaterialApp(home: SearchPage(initialQuery: 'before')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('展开筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('搜索书签'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Saved scope'));
    await tester.pumpAndSettle();
    expect(queries.last, {
      'query': 'Report >=5mb <=20mb >=2026-10-01 <=2026-10-31',
      'scopes': [path],
      'sortKey': 'size',
      'sortDesc': true,
      'category': 'doc',
      'hideDot': false,
      'caseSensitive': true,
    });
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      'Report',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'batch rename previews ordered names before showing actual results',
    (tester) async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(_engine, (call) async {
        calls.add(call);
        final apply = call.method == 'batchRename';
        return {
          'ok': !apply,
          if (apply) 'attempted': true,
          if (apply) 'succeeded': 1,
          'rows': [
            {
              'path': '/docs/a.txt',
              'target': '/docs/001_a.txt',
              'changed': true,
              'applied': apply,
            },
            {
              'path': '/docs/z.txt',
              'target': '/docs/002_z.txt',
              'changed': true,
              'applied': false,
              if (apply) 'error': '已存在同名项目',
            },
          ],
        };
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: BatchRenamePage(paths: ['/docs/z.txt', '/docs/a.txt']),
        ),
      );
      final apply = find.widgetWithText(FilledButton, '执行重命名');
      expect(tester.widget<FilledButton>(apply).onPressed, isNull);
      await tester.tap(find.text('顺序编号'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('检查并预览'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'previewBatchRename');
      expect((calls.single.arguments as Map)['items'], [
        {'path': '/docs/a.txt', 'newName': '001_a.txt'},
        {'path': '/docs/z.txt', 'newName': '002_z.txt'},
      ]);
      expect(find.text('预计重命名 2 项'), findsOneWidget);
      await tester.tap(apply);
      await tester.pumpAndSettle();
      expect(calls.last.method, 'batchRename');
      expect(find.text('已重命名 1 项 · 失败或冲突 1 项'), findsOneWidget);
      expect(find.text('已改为 /docs/001_a.txt'), findsOneWidget);
      expect(find.text('已存在同名项目'), findsOneWidget);
    },
  );
}
