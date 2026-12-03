import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile/pages/dupe_page.dart';

const _engine = MethodChannel('viewfile/engine');
final _messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

Map<String, Object> _file(String name, int mtime) => {
  'name': name,
  'path': '/storage/emulated/0/Download/$name',
  'size': 20 * 1024 * 1024,
  'mtime': mtime,
  'isDir': false,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    _messenger.setMockMethodCallHandler(_engine, null);
  });

  testWidgets('equal-size and equal-head files still need full equality', (
    tester,
  ) async {
    final files = [_file('a', 1), _file('b', 2)];
    _messenger.setMockMethodCallHandler(_engine, (call) async {
      switch (call.method) {
        case 'searchStart':
          return {'id': 1, 'total': files.length};
        case 'searchPage':
          return files;
        case 'hashHead':
          return {'ok': true, 'md5': 'same'};
        case 'hashFile':
          final path = (call.arguments as Map)['path'] as String;
          return {
            'ok': true,
            'sha256': path.endsWith('/a') ? 'a' * 64 : 'b' * 64,
          };
        default:
          throw StateError(call.method);
      }
    });
    await tester.pumpWidget(const MaterialApp(home: DupePage()));
    await tester.tap(find.text('开始'));
    await tester.pumpAndSettle();
    expect(find.text('未发现重复的大文件'), findsOneWidget);
    expect(find.byTooltip('删除所选'), findsNothing);
  });

  testWidgets('batch select retains one freshly verified copy', (tester) async {
    final files = [_file('a', 1), _file('b', 2), _file('c', 3)];
    final hashed = <String>[];
    final deleted = <String>[];
    _messenger.setMockMethodCallHandler(_engine, (call) async {
      switch (call.method) {
        case 'searchStart':
          return {'id': 1, 'total': files.length};
        case 'searchPage':
          return files;
        case 'hashHead':
          return {'ok': true, 'md5': 'same'};
        case 'hashFile':
          hashed.add((call.arguments as Map)['path'] as String);
          return {'ok': true, 'sha256': 'a' * 64};
        case 'delete':
          deleted.addAll(List<String>.from((call.arguments as Map)['paths']));
          return {'ok': true, 'deleted': deleted.length};
        default:
          throw StateError(call.method);
      }
    });
    await tester.pumpWidget(const MaterialApp(home: DupePage()));
    await tester.tap(find.text('开始'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('批量选择'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('每组留一份并选择其余文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除所选'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();

    expect(deleted, [files[1]['path'], files[2]['path']]);
    expect(hashed.last, files.first['path']);
    expect(hashed.where((path) => path == files.first['path']).length, 2);
  });
}
