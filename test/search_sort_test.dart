import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viewfile/pages/search_page.dart';

const _engine = MethodChannel('viewfile/engine');
const _scan = MethodChannel('viewfile/scan');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() => messenger.setMockMethodCallHandler(_scan, (_) async => null));
  tearDown(() {
    messenger.setMockMethodCallHandler(_scan, null);
    messenger.setMockMethodCallHandler(_engine, null);
  });

  testWidgets('默认按相关度排序，选「名称」才是严格字母序', (tester) async {
    SharedPreferences.setMockInitialValues({'searchScope': 1});
    final sortKeys = <String>[];
    messenger.setMockMethodCallHandler(_engine, (call) async {
      if (call.method == 'searchStart') {
        sortKeys.add((call.arguments as Map)['sortKey'] as String);
        return {'id': 1, 'total': 1};
      }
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
      const MaterialApp(home: SearchPage(initialQuery: 'report')),
    );
    await tester.pumpAndSettle();
    // 打开搜索时用的就是默认的相关度序，引擎不需要重排。
    expect(sortKeys.first, 'relevance');

    await tester.tap(find.byTooltip('排序'));
    await tester.pumpAndSettle();
    expect(find.text('相关度（默认）'), findsOneWidget);
    expect(find.text('名称'), findsOneWidget);
    // 相关度序没有升/降序：这条切换项不应该出现在面板里。
    expect(find.textContaining('当前：升序'), findsNothing);

    await tester.tap(find.text('名称'));
    await tester.pumpAndSettle();
    expect(sortKeys.last, 'name');

    await tester.tap(find.byTooltip('排序'));
    await tester.pumpAndSettle();
    // 选了名称以后才出现升/降序那条。
    expect(find.textContaining('当前：升序'), findsOneWidget);
    await tester.tap(find.text('相关度（默认）'));
    await tester.pumpAndSettle();
    expect(sortKeys.last, 'relevance');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
