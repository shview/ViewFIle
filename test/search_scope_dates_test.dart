import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viewfile/pages/dest_picker_page.dart';
import 'package:viewfile/pages/search_page.dart';

const _engine = MethodChannel('viewfile/engine');
const _scan = MethodChannel('viewfile/scan');
const _download = '/storage/emulated/0/Download';

Map<String, Object> _file(String name, {String? path}) => {
      'name': name,
      'path': path ?? '$_download/$name',
      'isDir': false,
      'size': 12,
      'mtime': 1,
    };

Widget _page(Widget child) => MaterialApp(home: child);

/// 等提示条（SnackBar）排队显示完并消失：它会盖住底部的多选操作栏
Future<void> settleSnackbars(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() => messenger.setMockMethodCallHandler(_scan, (_) async => null));
  tearDown(() {
    messenger.setMockMethodCallHandler(_scan, null);
    messenger.setMockMethodCallHandler(_engine, null);
  });

  /// 记录 searchStart 参数；searchPage 固定返回 [rows]
  List<Map<dynamic, dynamic>> recordQueries(List<Map<String, Object>> rows) {
    final queries = <Map<dynamic, dynamic>>[];
    messenger.setMockMethodCallHandler(_engine, (call) async {
      if (call.method == 'searchStart') {
        queries.add(call.arguments as Map);
        return {'id': queries.length, 'total': rows.length};
      }
      expect(call.method, 'searchPage');
      return rows;
    });
    return queries;
  }

  testWidgets('saved "current view" scope is not restored on a plain launch',
      (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 2});
    final queries = recordQueries([_file('report.txt')]);

    await tester.pumpWidget(_page(const SearchPage(initialQuery: 'report')));
    await tester.pumpAndSettle();

    // 回退到全盘：查询发往引擎且不带目录范围，结果照常显示
    expect(queries.single['scopes'], isNull);
    expect(find.text('report.txt'), findsOneWidget);
    expect(find.text('无匹配结果'), findsNothing);
  });

  testWidgets('"current view" scope is not persisted for the next session',
      (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    final queries = recordQueries([_file('report.txt')]);

    await tester.pumpWidget(_page(const SearchPage(initialQuery: 'report')));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('展开筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('当前界面'));
    await tester.pumpAndSettle();
    expect(find.text('范围：当前界面'), findsOneWidget);
    expect((await SharedPreferences.getInstance()).getInt('searchScope'), 1);

    // 关掉重开：仍是全盘
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(_page(const SearchPage(initialQuery: 'report')));
    await tester.pumpAndSettle();
    expect(queries, hasLength(2));
    expect(queries.last['scopes'], isNull);
    expect(find.text('范围：当前界面'), findsNothing);
  });

  testWidgets('relative date filters do not survive into a later session',
      (tester) async {
    SharedPreferences.setMockInitialValues({'searchDateMode': 'today'});
    final queries = recordQueries(const []);

    await tester.pumpWidget(_page(const SearchPage(initialQuery: 'report')));
    await tester.pumpAndSettle();
    expect(queries.single['query'], 'report'); // 上次保存的“今天”不再生效

    await tester.tap(find.byTooltip('展开筛选'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('今天'));
    await tester.pumpAndSettle();
    expect(queries.last['query'], 'report today');
    expect(
      (await SharedPreferences.getInstance()).getString('searchDateMode'),
      isNull,
    );
  });

  testWidgets('opening the search page for a folder scopes the query to it',
      (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    final queries = recordQueries(const []);
    const dir = '$_download/Reports';

    await tester.pumpWidget(_page(const SearchPage(
      initialDir: dir,
      folderScope: true,
      initialQuery: 'report',
    )));
    await tester.pumpAndSettle();

    expect(queries.single['scopes'], [dir]);
    // 范围提示可见，面板里选中的也是“当前目录”
    expect(find.text('目录：$dir'), findsOneWidget);
    await tester.tap(find.byTooltip('展开筛选'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<SegmentedButton<int>>(find.byType(SegmentedButton<int>)).selected,
      {0},
    );
  });

  testWidgets('without a folder the saved scope is kept', (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    final queries = recordQueries(const []);

    await tester.pumpWidget(_page(const SearchPage(
      initialDir: '$_download/Reports',
      initialQuery: 'report',
    )));
    await tester.pumpAndSettle();

    expect(queries.single['scopes'], isNull);
    expect(find.text('目录：$_download/Reports'), findsNothing);
  });

  testWidgets('select all covers results that are not loaded yet',
      (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    const total = 900; // 不超过 2000：以前只选中已加载的第一页
    var pathRequests = 0;
    messenger.setMockMethodCallHandler(_engine, (call) async {
      switch (call.method) {
        case 'searchStart':
          return {'id': 1, 'total': total};
        case 'searchPage':
          final args = call.arguments as Map;
          final offset = args['offset'] as int;
          final count = args['count'] as int;
          return [
            for (var i = offset; i < offset + count && i < total; i++)
              _file('file-$i.txt'),
          ];
        case 'searchPaths':
          pathRequests++;
          return [for (var i = 0; i < total; i++) '$_download/file-$i.txt'];
      }
      throw StateError(call.method);
    });

    await tester.pumpWidget(_page(const SearchPage(initialQuery: 'report')));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('file-0.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全选'));
    await tester.pumpAndSettle();

    expect(pathRequests, 1);
    expect(find.text('已选 $total 项'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });

  testWidgets('start date includes the chosen day', (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    final queries = recordQueries(const []);

    await tester.pumpWidget(_page(const SearchPage()));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('展开筛选'));
    await tester.pumpAndSettle();
    final from = find.byWidgetPredicate((w) =>
        w is TextField && w.decoration?.hintText == '起 2024-01-01');
    final to = find.byWidgetPredicate((w) =>
        w is TextField && w.decoration?.hintText == '止 2025-12-31');

    await tester.enterText(from, '2026-10-01');
    await tester.pump(const Duration(milliseconds: 150));
    expect(queries.last['query'], '>=2026-10-01');

    // 起 = 止：选中的那一天应当有结果（以前是 >起始日，当天被排除）
    await tester.enterText(to, '2026-10-01');
    await tester.pump(const Duration(milliseconds: 150));
    expect(queries.last['query'], '>=2026-10-01 <=2026-10-01');
  });

  testWidgets('archive entries are never deleted or moved', (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    final real = _file('report.pdf');
    final inZip = _file('readme.txt', path: '$_download/docs.zip!/docs/readme.txt');
    final deleted = <List<String>>[];
    final moved = <List<String>>[];
    final listDirCalls = <String>[];
    messenger.setMockMethodCallHandler(_engine, (call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'searchStart':
          return {'id': 1, 'total': 2};
        case 'searchPage':
          return [real, inZip];
        case 'listDir':
          listDirCalls.add(args['path'] as String);
          return {'ok': true, 'entries': const []};
        case 'delete':
          deleted.add(List<String>.from(args['paths'] as List));
          return {'ok': true, 'deleted': 1};
        case 'transfer':
          moved.add(List<String>.from(args['paths'] as List));
          return {'ok': true, 'succeeded': 1};
      }
      throw StateError(call.method);
    });
    const notice = '压缩包内的条目不能单独删除、复制、移动或改名';

    await tester.pumpWidget(_page(const SearchPage(initialQuery: 're')));
    await tester.pumpAndSettle();

    // 只选中压缩包内条目：提示原因，不发删除/移动请求
    await tester.longPress(find.text('readme.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining(notice), findsOneWidget);
    expect(find.text('永久删除？'), findsNothing);
    await settleSnackbars(tester); // 提示条会挡住底部操作栏
    await tester.tap(find.text('移动到'));
    await tester.pumpAndSettle();
    expect(find.byType(DestPickerPage), findsNothing);
    await settleSnackbars(tester);
    expect(deleted, isEmpty);
    expect(moved, isEmpty);

    // 混合选择：只把真实路径交给引擎
    await tester.tap(find.text('report.pdf'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.text('移动到'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择此处'));
    await tester.pumpAndSettle();
    expect(moved, [[real['path']]]);

    await tester.longPress(find.text('report.pdf'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('readme.txt'));
    await tester.pumpAndSettle();
    await settleSnackbars(tester);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(deleted, [[real['path']]]);
  });

  testWidgets('a rejected operation shows the engine reason, never "null"',
      (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    messenger.setMockMethodCallHandler(_engine, (call) async {
      switch (call.method) {
        case 'searchStart':
          return {'id': 1, 'total': 1};
        case 'searchPage':
          return [_file('report.pdf')];
        case 'listDir':
          return {'ok': true, 'entries': const []};
        case 'transfer':
          return {'ok': false, 'error': '扫描请求优先，请稍后再试'};
        case 'delete':
          return {'ok': false, 'error': '扫描请求优先，请稍后再试'};
      }
      throw StateError(call.method);
    });

    await tester.pumpWidget(_page(const SearchPage(initialQuery: 'report')));
    await tester.pumpAndSettle();
    await tester.longPress(find.text('report.pdf'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('移动到'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('选择此处'));
    await tester.pumpAndSettle();
    // 结果提示排在“移动 1 项到 …”之后显示
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(find.text('移动失败：扫描请求优先，请稍后再试'), findsOneWidget);
    expect(find.textContaining('null'), findsNothing);

    await settleSnackbars(tester);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除失败：扫描请求优先，请稍后再试'), findsOneWidget);
    expect(find.textContaining('null'), findsNothing);
  });
}
