import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile/pages/file_category_editor.dart';
import 'package:viewfile/utils/file_category_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('存储与校验（纯函数）', () {
    test('默认值就是内置 6 类，且都标记为 builtin', () {
      final defaults = defaultCategories();
      expect(defaults.length, 6);
      expect(defaults.map((c) => c.id).toList(), [
        'image', 'video', 'audio', 'doc', 'apk', 'archive',
      ]);
      expect(defaults.every((c) => c.builtin), isTrue);
      expect(defaults.every((c) => c.extensions.isNotEmpty), isTrue);
    });

    test('扩展名归一化：去空格、去点、转小写、去重、丢空项', () {
      expect(
        normalizeExtensions(['  .JPG ', 'jpg', 'PNG', '', '  ', '.']),
        {'jpg', 'png'},
      );
    });

    test('编码后再解析仍是同一批类别（自定义类跟在内置类后面）', () {
      final custom = FileCategory(
        id: 'custom-1',
        name: '设计稿',
        extensions: normalizeExtensions(['psd', 'sketch']),
      );
      final categories = [...defaultCategories(), custom];
      final parsed = parseCategories(encodeCategories(categories));
      expect(parsed.length, 7);
      expect(parsed.first.id, 'image');
      expect(parsed.last.id, 'custom-1');
      expect(parsed.last.extensions, {'psd', 'sketch'});
    });

    test('空/坏 JSON 退回默认值；缺内置类时补回来', () {
      expect(parseCategories(null).length, 6);
      expect(parseCategories('not json').length, 6);
      expect(parseCategories('{}').length, 6);
      // 只留一个合法的自定义类：内置 6 类必须被补全。
      final parsed = parseCategories(
        '[{"id":"custom-9","name":"我的一类","ext":"log"}]',
      );
      expect(parsed.any((c) => c.id == 'custom-9'), isTrue);
      for (final id in builtinIds) {
        expect(parsed.any((c) => c.id == id), isTrue, reason: '缺少内置类 $id');
      }
    });

    test('隐藏与改名不会丢掉扩展名', () {
      final image = defaultCategories().first;
      final renamed = image.copyWith(name: '相片', hidden: true);
      expect(renamed.name, '相片');
      expect(renamed.hidden, isTrue);
      expect(renamed.extensions, image.extensions);
      expect(renamed.builtin, isTrue);
    });

    test('校验：空名称、超长名称、空扩展名、同名、与另一类完全撞车', () {
      final all = defaultCategories();
      final base = all.first;
      String? check(FileCategory candidate) =>
          validateCategory(candidate, all: all, originalId: candidate.id);

      expect(check(base.copyWith(name: '  ')), '名称不能为空');
      expect(check(base.copyWith(name: 'x' * 25)), contains('最多'));
      expect(
        check(FileCategory(id: 'custom-2', name: '空', extensions: const {})),
        '至少填一个扩展名',
      );
      expect(
        check(FileCategory(id: 'custom-3', name: '图片', extensions: const {'jpg'}))
            ?.toString(),
        contains('同名'),
      );
      // 与内置 image 的扩展名完全一致 → 提醒
      expect(
        check(FileCategory(id: 'custom-4', name: '另一类', extensions: all.first.extensions)),
        contains('完全相同'),
      );
      expect(check(base), isNull);
    });

    test('搜索页 chip：隐藏的类别不出现，顺序跟配置走', () {
      final categories = [
        defaultCategories().first.copyWith(name: '照片'),
        defaultCategories()[1].copyWith(hidden: true),
        defaultCategories()[2],
      ];
      final chips = categoryChips(categories);
      expect(chips.first, (null, '全部'));
      expect(chips.map((c) => c.$2).toList(), ['全部', '照片', '音频']);
      expect(categoryExtensions(categories, 'image'), {'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp', 'dng', 'avif'});
      // 隐藏只是不在搜索页显示，扩展名集合本身不变。
      expect(categoryExtensions(categories, 'video'), isNotEmpty);
      expect(categoryExtensions(categories, 'no-such'), isEmpty);
    });
  });

  testWidgets('编辑器：列出内置类、能新增自定义类并把结果返回', (tester) async {
    List<FileCategory>? result;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              result = await showCategoryEditor(context, defaultCategories());
            },
            child: const Text('打开'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('文件类别'), findsOneWidget);
    expect(find.text('图片'), findsOneWidget);
    expect(find.text('文档'), findsOneWidget);

    await tester.dragUntilVisible(
      find.text('新增类别'),
      find.byType(ListView).first,
      const Offset(0, -120),
    );
    await tester.tap(find.text('新增类别'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '设计稿');
    await tester.enterText(find.byType(TextField).last, 'psd, .SKETCH');
    await tester.tap(find.text('保存').last);
    await tester.pumpAndSettle();

    expect(find.text('设计稿'), findsOneWidget);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    final added = result!.firstWhere((c) => c.name == '设计稿');
    expect(added.id, startsWith('custom-'));
    expect(added.extensions, {'psd', 'sketch'});
    expect(added.builtin, isFalse);
    expect(result!.length, 7);
  });
}
