import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile/pages/apk_page.dart';
import 'package:viewfile/pages/dest_picker_page.dart';
import 'package:viewfile/pages/storage_analysis_page.dart';
import 'package:viewfile/utils/format.dart';

const _engine = MethodChannel('viewfile/engine');
const _scan = MethodChannel('viewfile/scan');
const _sdcard = '/storage/emulated/0';
final _messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

/// 模拟引擎发布新索引（viewfile/scan 事件通道）
Future<void> _publish(int revision) => _messenger.handlePlatformMessage(
      _scan.name,
      const StandardMethodCodec()
          .encodeSuccessEnvelope({'type': 'indexPublished', 'revision': revision}),
      null,
    );

/// 等重载的去抖定时器触发并完成后续帧
Future<void> _settleReload(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 300));
  await tester.pumpAndSettle();
}

/// 等提示条（SnackBar）排队显示完并消失
Future<void> _settleSnackbars(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  }
}

Map<String, Object?> _apk(String name,
        {String? ver, int mtime = 0, int size = 20, String? pkg}) =>
    {
      'name': name,
      'path': '$_sdcard/Download/$name',
      'isDir': false,
      'size': size,
      'mtime': mtime,
      'ver': ver,
      'pkg': pkg,
    };

/// [text] 所在行里用来勾选的 IconButton（行首；行尾还有安装按钮）
Finder _leadingIcon(String text) => find
    .descendant(
      of: find.ancestor(of: find.text(text), matching: find.byType(ListTile)),
      matching: find.byType(IconButton),
    )
    .first;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => _messenger.setMockMethodCallHandler(_scan, (_) async => null));
  tearDown(() {
    _messenger.setMockMethodCallHandler(_scan, null);
    _messenger.setMockMethodCallHandler(_engine, null);
  });

  test('failure text shows the engine reason when counts are missing', () {
    const reason = '扫描请求优先，请稍后再试';
    String partial(int done, int failed) => '部分失败：$done 成功，$failed 失败';

    expect(opFailureText({'ok': false, 'error': reason}, '删除', (_, _) => 'x'),
        '删除失败：$reason');
    expect(opFailureText({'ok': false, 'error': reason}, '移动', (_, _) => 'x'),
        '移动失败：$reason');
    // 有计数：照常显示计数
    expect(
      opFailureText(
          {'ok': false, 'succeeded': 2, 'failedCount': 1, 'error': 'x'},
          '移动',
          partial),
      '部分失败：2 成功，1 失败',
    );
    expect(
      opFailureText(
          {'ok': false, 'deleted': 3, 'failedCount': 2},
          '删除',
          (done, failed) => '部分失败：已删 $done 项，失败 $failed 项',
          doneKey: 'deleted'),
      '部分失败：已删 3 项，失败 2 项',
    );
    // 既没有原因也没有计数：也不能输出 null
    expect(opFailureText({'ok': false}, '复制', partial), '部分失败：0 成功，0 失败');
  });

  group('destination picker', () {
    Finder upButton() => find.ancestor(
          of: find.byTooltip('上一级'),
          matching: find.byType(IconButton),
        );

    Future<void> pushPicker(WidgetTester tester, {String initialDir = '/'}) async {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (_) =>
                      DestPickerPage(title: '选择位置', initialDir: initialDir),
                ),
              ),
              child: const Text('打开'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
    }

    testWidgets('back at / leaves the picker instead of throwing', (tester) async {
      _messenger.setMockMethodCallHandler(_engine, (call) async {
        if (call.method == 'listDir') return {'ok': true, 'entries': const []};
        return null;
      });
      await pushPicker(tester);
      expect(find.text('/'), findsOneWidget);
      expect(tester.widget<IconButton>(upButton()).onPressed, isNull);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(DestPickerPage), findsNothing);
      expect(find.text('打开'), findsOneWidget);
    });

    testWidgets('picker climbs up to / and then leaves on back', (tester) async {
      final listed = <String>[];
      _messenger.setMockMethodCallHandler(_engine, (call) async {
        if (call.method == 'listDir') {
          listed.add((call.arguments as Map)['path'] as String);
          return {'ok': true, 'entries': const []};
        }
        return null;
      });
      await pushPicker(tester, initialDir: '/storage/emulated');
      expect(listed, ['/storage/emulated']);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(listed, ['/storage/emulated', '/storage']);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(listed, ['/storage/emulated', '/storage', '/']);
      expect(find.text('/'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(DestPickerPage), findsNothing);
    });

    testWidgets('new folder reports an existing name and a failed mkdir',
        (tester) async {
      var exists = true;
      var created = false;
      final mkdirs = <String>[];
      var reloads = 0;
      _messenger.setMockMethodCallHandler(_engine, (call) async {
        if (call.method == 'mkdir') {
          mkdirs.add((call.arguments as Map)['path'] as String);
          return created;
        }
        if (call.method == 'listDir') {
          final path = (call.arguments as Map)['path'] as String;
          if (path == _sdcard) reloads++;
          return exists || path == _sdcard
              ? {'ok': true, 'entries': const []}
              : {'ok': false, 'error': '不存在'};
        }
        return null;
      });
      await tester.pumpWidget(
          const MaterialApp(home: DestPickerPage(title: '复制到...')));
      await tester.pumpAndSettle();

      Future<void> create(String name) async {
        await tester.tap(find.byTooltip('新建文件夹'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), name);
        await tester.tap(find.text('创建'));
        await tester.pumpAndSettle();
      }

      // 同名已存在
      await create('新建');
      expect(find.text('新建失败：“新建”已存在'), findsOneWidget);
      expect(mkdirs, isEmpty);
      await _settleSnackbars(tester);

      // mkdir 失败
      exists = false;
      await create('第二个');
      expect(find.text('新建文件夹失败（无权限或名称无效）'), findsOneWidget);
      expect(mkdirs, ['$_sdcard/第二个']);
      expect(reloads, 1);
      await _settleSnackbars(tester);

      // 成功：刷新列表，没有失败提示
      created = true;
      await create('第三个');
      expect(find.textContaining('失败'), findsNothing);
      expect(reloads, 2);
    });
  });

  group('APK page', () {
    Map<String, Object> apkMeta(List<Map<String, Object?>> files) => {
          'ok': true,
          'items': [
            for (final f in files)
              {
                'path': f['path'],
                'pkg': f['pkg'] ?? 'com.example.app',
                'ver': f['ver'],
              },
          ],
        };

    testWidgets('list reloads after the index is published without blanking',
        (tester) async {
      var files = [_apk('old.apk', ver: '1.0'), _apk('new.apk', ver: '2.0')];
      var starts = 0;
      final slowReload = Completer<Map<String, Object?>>();
      _messenger.setMockMethodCallHandler(_engine, (call) async {
        switch (call.method) {
          case 'searchStart':
            starts++;
            // 删除后立刻重查拿到旧库；索引发布后的重载先挂起，观察旧列表是否保留
            return starts == 2
                ? slowReload.future
                : {'id': starts, 'total': files.length};
          case 'searchPage':
            return files;
          case 'apkMeta':
            return apkMeta(files);
        }
        return null;
      });
      await tester.pumpWidget(const MaterialApp(home: ApkPage()));
      await tester.pumpAndSettle();
      await tester.tap(find.text('com.example.app')); // 展开分组
      await tester.pumpAndSettle();
      expect(find.text('old.apk'), findsOneWidget);
      await tester.tap(_leadingIcon('old.apk'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('删除所选'), findsOneWidget);

      // 新索引里 old.apk 已被删除
      files = [_apk('new.apk', ver: '2.0')];
      await _publish(1);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(starts, 2);
      // 重载期间：旧列表仍在，不闪加载圈
      expect(find.text('old.apk'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      slowReload.complete({'id': 2, 'total': files.length});
      await tester.pumpAndSettle();
      expect(find.text('old.apk'), findsNothing);
      expect(find.text('new.apk'), findsOneWidget);
      // 已删除文件的选中状态一并清掉
      expect(find.byTooltip('删除所选'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });

    testWidgets('select old keeps the highest version, not the newest file',
        (tester) async {
      // 1.0 是重新下载的（修改时间最新）：按版本它才是旧版
      final reDownloaded = _apk('app-1.0.apk', ver: '1.0', mtime: 3000);
      final middle = _apk('app-1.2.apk', ver: '1.2', mtime: 2000);
      final highest = _apk('app-1.10.apk', ver: '1.10', mtime: 1000);
      // 这一组读不到完整版本号：退回修改时间（保留最新的那份）
      final fallbackOld = _apk('tool-old.apk',
          ver: null, mtime: 2000, pkg: 'com.example.tool');
      final fallbackKept = _apk('tool-new.apk',
          ver: '1.0', mtime: 9000, pkg: 'com.example.tool');
      final files = [reDownloaded, middle, highest, fallbackOld, fallbackKept];
      final deleted = <List<String>>[];
      _messenger.setMockMethodCallHandler(_engine, (call) async {
        switch (call.method) {
          case 'searchStart':
            return {'id': 1, 'total': files.length};
          case 'searchPage':
            return files;
          case 'apkMeta':
            return apkMeta(files);
          case 'delete':
            deleted.add(List<String>.from((call.arguments as Map)['paths'] as List));
            return {'ok': true, 'deleted': 4};
        }
        return null;
      });
      await tester.pumpWidget(const MaterialApp(home: ApkPage()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('全选旧版本'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('删除所选'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(
        deleted.single,
        unorderedEquals([
          reDownloaded['path'],
          middle['path'],
          fallbackOld['path'],
        ]),
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    });
  });

  testWidgets('storage analysis refreshes sizes when the index is published',
      (tester) async {
    const mb = 1024 * 1024;
    var dcimSize = 0;
    var downloadSize = 10 * mb;
    var innerSize = 10 * mb;
    _messenger.setMockMethodCallHandler(_engine, (call) async {
      if (call.method != 'listDir') return null;
      final path = (call.arguments as Map)['path'] as String;
      return {
        'ok': true,
        'entries': [
          if (path == _sdcard) ...[
            {
              'name': 'Download',
              'path': '$_sdcard/Download',
              'isDir': true,
              'size': 0,
              'dirSize': downloadSize,
            },
            {
              'name': 'DCIM',
              'path': '$_sdcard/DCIM',
              'isDir': true,
              'size': 0,
              'dirSize': dcimSize,
            },
          ],
          if (path == '$_sdcard/Download')
            {'name': 'a.bin', 'path': '$_sdcard/Download/a.bin', 'isDir': false, 'size': innerSize},
        ],
      };
    });
    await tester.pumpWidget(const MaterialApp(home: StorageAnalysisPage()));
    await tester.pumpAndSettle();
    // 首次建索引时目录还没有大小：被隐藏
    expect(find.text('Download'), findsOneWidget);
    expect(find.text('DCIM'), findsNothing);
    await tester.tap(find.text('Download')); // 展开
    await tester.pumpAndSettle();
    expect(find.text('a.bin'), findsOneWidget);

    dcimSize = 5 * mb;
    downloadSize = 6 * mb;
    innerSize = 1 * mb;
    await _publish(1);
    await _settleReload(tester);
    expect(find.text('DCIM'), findsOneWidget);
    final innerRow = find.ancestor(
      of: find.text('a.bin'),
      matching: find.byType(InkWell),
    );
    expect(
      find.descendant(of: innerRow, matching: find.text(fmtSize(mb))),
      findsOneWidget,
    );
    expect(
      find.descendant(of: innerRow, matching: find.text(fmtSize(10 * mb))),
      findsNothing,
    );

    // 饼图也跟着刷新
    await tester.tap(find.byTooltip('切换到饼图'));
    await tester.pumpAndSettle();
    expect(find.text('DCIM'), findsOneWidget);
    dcimSize = 0;
    await _publish(2);
    await _settleReload(tester);
    expect(find.text('DCIM'), findsNothing);
    expect(find.text('Download'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
