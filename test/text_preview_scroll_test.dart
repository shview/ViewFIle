import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile/pages/text_preview_page.dart';

const _engine = MethodChannel('viewfile/engine');
final _messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// 名为 [text] 的行当前是否在屏幕内（只看列表里的行，不匹配搜索框里的输入）
bool _visible(WidgetTester tester, String text) {
  final finder = find.descendant(
    of: find.byType(ListView),
    matching: find.textContaining(text),
  );
  if (finder.evaluate().isEmpty) return false;
  final rect = tester.getRect(finder);
  return rect.top >= 0 && rect.bottom <= 600;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() => _messenger.setMockMethodCallHandler(_engine, null));

  /// 打开预览页：内容全部来自假引擎的 readText；路径在本机不存在，
  /// 页面只会做一次“文件是否存在”的探测，不读也不写任何真实文件
  Future<void> openPreview(WidgetTester tester, String name, String text) async {
    _messenger.setMockMethodCallHandler(_engine, (call) async {
      if (call.method == 'readText') {
        return {'ok': true, 'b64': base64Encode(utf8.encode(text))};
      }
      return null;
    });
    await tester.pumpWidget(MaterialApp(
      home: TextPreviewPage(path: '/nonexistent-viewfile-test/$name'),
    ));
    // 那次探测是真实 I/O，要借真实事件循环走一步
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pumpAndSettle();
  }

  Future<void> search(WidgetTester tester, String query) async {
    await tester.tap(find.byTooltip('文内搜索'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), query);
    await tester.pumpAndSettle();
  }

  testWidgets('jumping to a match whose row is not built scrolls to it',
      (tester) async {
    const lines = 3000;
    const needleLine = 2500;
    final text = [
      for (var i = 0; i < lines; i++)
        if (i == needleLine) 'NEEDLE line $i' else 'line $i',
    ].join('\n');
    await openPreview(tester, 'sample.txt', text);
    expect(find.text('line 0'), findsOneWidget);
    expect(find.textContaining('NEEDLE'), findsNothing); // 行还没构建

    await search(tester, 'NEEDLE');

    // 计数在走，页面也真的滚到了那一行（以前只走计数、页面不动）
    expect(find.text('1/1'), findsOneWidget);
    expect(_visible(tester, 'NEEDLE'), isTrue);
  });

  testWidgets('next and previous jump between distant matches', (tester) async {
    const lines = 1500;
    final text = [
      for (var i = 0; i < lines; i++)
        if (i == 100 || i == 1400) 'KEY$i' else 'line $i',
    ].join('\n');
    await openPreview(tester, 'log.txt', text);
    await search(tester, 'KEY');
    expect(find.text('1/2'), findsOneWidget);
    expect(_visible(tester, 'KEY100'), isTrue);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_down));
    await tester.pumpAndSettle();
    expect(find.text('2/2'), findsOneWidget);
    expect(_visible(tester, 'KEY1400'), isTrue);

    await tester.tap(find.byIcon(Icons.keyboard_arrow_up));
    await tester.pumpAndSettle();
    expect(find.text('1/2'), findsOneWidget);
    expect(_visible(tester, 'KEY100'), isTrue);
  });
}
