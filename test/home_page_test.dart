import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viewfile/pages/home_page.dart';
import 'package:viewfile/pages/search_page.dart';

const _engine = MethodChannel('viewfile/engine');
const _scan = MethodChannel('viewfile/scan');
const _sdcard = '/storage/emulated/0';

/// 测试专用的应答函数用它表示“这个方法我不处理”
const _skip = Object();

Map<String, Object> _entry(String name, {bool isDir = false, String? path}) => {
      'name': name,
      'path': path ?? '$_sdcard/$name',
      'isDir': isDir,
      'size': 12,
      'mtime': 1,
    };

/// 主页启动所需的常规应答；[handle] 先处理测试关心的方法
Future<Object?> Function(MethodCall) _engineHandler({
  required Future<Object?> Function(MethodCall call) handle,
  List<Map<String, Object>> entries = const [],
  List<Map<String, Object>> Function(String path)? listDir,
  bool root = false,
}) =>
    (call) async {
      final custom = await handle(call);
      if (!identical(custom, _skip)) return custom;
      switch (call.method) {
        case 'hasPermission':
          return true;
        case 'hasRoot':
          return root;
        case 'ensureIndexLoaded':
          return 3;
        case 'needsRescan':
          return false;
        case 'listDir':
          final path = (call.arguments as Map)['path'] as String;
          return {'ok': true, 'entries': listDir?.call(path) ?? entries};
        case 'stats':
          return {'root': root};
        case 'startSync':
          return {'ok': true};
      }
      return null;
    };

void _mockEngine(Future<Object?> Function(MethodCall) handler) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_scan, (_) async => null);
  messenger.setMockMethodCallHandler(_engine, handler);
}

/// 顶栏标题（路径条里也有同名文字，所以限定在 AppBar 里找）
Finder _title(String text) =>
    find.descendant(of: find.byType(AppBar), matching: find.text(text));

Future<void> _openHome(WidgetTester tester, {bool pushed = false}) async {
  if (!pushed) {
    await tester.pumpWidget(const MaterialApp(home: HomePage()));
  } else {
    // 主页不是第一个路由时，“离开页面”= 弹出主页，便于观察
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => const HomePage()),
            ),
            child: const Text('打开主页'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开主页'));
  }
  await tester.pumpAndSettle();
}

/// 打开条目的详情面板
Future<void> _openDetail(WidgetTester tester, String name) async {
  await tester.tap(find.text(name));
  await tester.pumpAndSettle();
}

/// 等提示条（SnackBar）排队显示完并消失：它会盖住底部的多选操作栏
Future<void> _settleSnackbars(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }
}

Future<void> _typeQuery(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(TextField).first, text);
  await tester.pump(const Duration(milliseconds: 150));
  await tester.pumpAndSettle();
}

/// 让挂起的哈希返回并等结果框出现。校验结束后会 await 一次扫描订阅的取消，
/// 那个 Future 在根 zone 完成，假时钟排不到，要借真实事件循环走一步。
Future<void> _finishHash(WidgetTester tester, Completer<Map<String, Object?>> pending) async {
  pending.complete({
    'ok': true,
    'md5': 'a',
    'sha1': 'b',
    'sha256': 'c',
    'elapsedMs': 5,
  });
  await tester.pump();
  await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(_scan, null);
    messenger.setMockMethodCallHandler(_engine, null);
  });

  testWidgets('"search in this folder" opens the search page scoped to the folder',
      (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1}); // 上次是全盘
    final queries = <Map<dynamic, dynamic>>[];
    _mockEngine(_engineHandler(
      handle: (call) async {
        if (call.method == 'searchStart') {
          queries.add(call.arguments as Map);
          return {'id': 1, 'total': 0};
        }
        return _skip;
      },
      listDir: (path) => [
        if (path == _sdcard)
          _entry('Download', isDir: true)
        else
          _entry('report.pdf', path: '$_sdcard/Download/report.pdf'),
      ],
    ));
    await _openHome(tester);
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();

    await _openDetail(tester, 'report.pdf');
    await tester.tap(find.text('在此文件夹内搜索'));
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    await _typeQuery(tester, 'report');

    expect(queries.single['scopes'], ['$_sdcard/Download']);
    expect(find.text('目录：$_sdcard/Download'), findsOneWidget);
  });

  testWidgets('the plain search entry keeps the saved scope', (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    final queries = <Map<dynamic, dynamic>>[];
    _mockEngine(_engineHandler(
      entries: [_entry('report.pdf')],
      handle: (call) async {
        if (call.method == 'searchStart') {
          queries.add(call.arguments as Map);
          return {'id': 1, 'total': 0};
        }
        return _skip;
      },
    ));
    await _openHome(tester);
    await tester.tap(find.text('搜索 3 条索引…'));
    await tester.pumpAndSettle();
    expect(find.byType(SearchPage), findsOneWidget);
    await _typeQuery(tester, 'report');

    expect(queries.single['scopes'], isNull);
    expect(find.text('目录：$_sdcard'), findsNothing);
  });

  testWidgets('hash finishing after back closed the progress dialog keeps the page',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final pending = Completer<Map<String, Object?>>();
    _mockEngine(_engineHandler(
      entries: [_entry('report.pdf')],
      handle: (call) async =>
          call.method == 'hashFile' ? pending.future : _skip,
    ));
    await _openHome(tester);
    await _openDetail(tester, 'report.pdf');
    await tester.tap(find.text('校验'));
    await tester.pump();
    await tester.pump();
    expect(find.text('校验中…'), findsOneWidget);

    // 返回键关掉进度框
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('校验中…'), findsNothing);

    await _finishHash(tester, pending);

    // 结果框显示在主页之上，主页没有被弹出栈
    expect(find.text('校验 · report.pdf'), findsOneWidget);
    expect(find.byType(HomePage), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.byType(HomePage), findsOneWidget);
    expect(find.text('report.pdf'), findsOneWidget);
  });

  testWidgets('hash result still shows when the progress dialog stays open',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final pending = Completer<Map<String, Object?>>();
    _mockEngine(_engineHandler(
      entries: [_entry('report.pdf')],
      handle: (call) async =>
          call.method == 'hashFile' ? pending.future : _skip,
    ));
    await _openHome(tester);
    await _openDetail(tester, 'report.pdf');
    await tester.tap(find.text('校验'));
    // 进度框里有无限转动的进度条，不能用 pumpAndSettle
    await tester.pump();
    await tester.pump();
    expect(find.text('校验中…'), findsOneWidget);

    await _finishHash(tester, pending);
    expect(find.text('校验中…'), findsNothing);
    expect(find.text('校验 · report.pdf'), findsOneWidget);
    expect(find.byType(HomePage), findsOneWidget);
  });

  testWidgets('rejected delete and move show the engine reason, never "null"',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    _mockEngine(_engineHandler(
      entries: [_entry('report.pdf')],
      handle: (call) async => switch (call.method) {
        'delete' || 'transfer' =>
          {'ok': false, 'error': '扫描请求优先，请稍后再试'},
        _ => _skip,
      },
    ));
    await _openHome(tester);

    await _openDetail(tester, 'report.pdf');
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(find.text('删除失败：扫描请求优先，请稍后再试'), findsOneWidget);
    expect(find.textContaining('null'), findsNothing);
    await _settleSnackbars(tester);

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
  });

  testWidgets('back at the filesystem root leaves the home page', (tester) async {
    SharedPreferences.setMockInitialValues({});
    _mockEngine(_engineHandler(
      handle: (_) async => _skip,
      root: true,
      listDir: (path) => [
        if (path == _sdcard)
          _entry('Download', isDir: true)
        else if (path == '/')
          _entry('storage', isDir: true, path: '/storage'),
      ],
    ));
    await _openHome(tester, pushed: true);

    // 子目录：返回键回上一级，页面还在
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();
    expect(_title('Download'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_title('内部存储'), findsOneWidget);
    expect(find.byType(HomePage), findsOneWidget);

    // 根目录 `/`：上面没有目录可回退，返回键直接离开页面（以前被吞掉）
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('根目录 /'));
    await tester.pumpAndSettle();
    expect(_title('根目录 /'), findsOneWidget);
    final up = find.ancestor(
      of: find.byTooltip('上一级'),
      matching: find.byType(IconButton),
    );
    expect(tester.widget<IconButton>(up).onPressed, isNull);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(HomePage), findsNothing);
    expect(find.text('打开主页'), findsOneWidget);
  });

  testWidgets('archive entries are never sent to delete', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final deleted = <List<String>>[];
    final inZip = {
      ..._entry('guide.pdf'),
      'path': '$_sdcard/docs.zip!/docs/guide.pdf',
    };
    _mockEngine(_engineHandler(
      entries: [_entry('report.pdf'), inZip],
      handle: (call) async {
        if (call.method == 'delete') {
          deleted.add(List<String>.from((call.arguments as Map)['paths'] as List));
          return {'ok': true, 'deleted': 1};
        }
        return _skip;
      },
    ));
    await _openHome(tester);

    // 详情面板：只提示，不弹确认框，不发删除请求
    await _openDetail(tester, 'guide.pdf');
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('压缩包内的条目不能单独删除'), findsOneWidget);
    expect(find.text('永久删除？'), findsNothing);
    expect(deleted, isEmpty);
    await tester.binding.handlePopRoute(); // 收起详情面板
    await tester.pumpAndSettle();
    await _settleSnackbars(tester);

    // 多选：压缩包内条目被剔除，确认框里写明跳过了几项
    await tester.longPress(find.text('report.pdf'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全选当前列表'));
    await tester.pumpAndSettle();
    expect(find.text('已选 2 项'), findsOneWidget);
    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('将删除 1 个文件、0 个文件夹：'), findsOneWidget);
    expect(find.textContaining('已跳过 1 项'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(deleted, [['$_sdcard/report.pdf']]);
  });

  testWidgets('about dialog shows the installed version', (tester) async {
    SharedPreferences.setMockInitialValues({});
    _mockEngine(_engineHandler(
      handle: (call) async => call.method == 'appVersion' ? '1.1.1' : _skip,
    ));
    await _openHome(tester);
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('关于'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关于'));
    await tester.pumpAndSettle();

    expect(find.text('1.1.1'), findsOneWidget);
    expect(find.text('0.3.0 (M5)'), findsNothing);
  });

  testWidgets('about dialog shows no version rather than a stale one', (tester) async {
    SharedPreferences.setMockInitialValues({});
    _mockEngine(_engineHandler(handle: (_) async => _skip));
    await _openHome(tester);
    await tester.tap(find.byTooltip('Open navigation menu'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('关于'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('关于'));
    await tester.pumpAndSettle();

    expect(find.text('ViewFile'), findsOneWidget);
    expect(find.text('0.3.0 (M5)'), findsNothing);
    expect(find.text('Version'), findsNothing);
  });
}
