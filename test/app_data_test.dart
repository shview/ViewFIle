import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile/pages/app_data_page.dart';
import 'package:viewfile/utils/app_data_lines.dart';

const _engine = MethodChannel('viewfile/engine');

/// 一份「有 root、两个包」的画像数据，字段名与 `Engine.buildAppDataProfiles` 一致。
Map<String, Object?> _rootPayload() => {
      'rootAvailable': true,
      'packages': [
        {
          'pkg': 'com.tencent.mm',
          'totalSize': 3 * 1024 * 1024,
          'roots': [
            {
              'kind': 'PRIVATE',
              'label': '/data/data',
              'path': '/data/data/com.tencent.mm',
              'size': 2 * 1024 * 1024,
              'count': 900,
              'indexed': true,
            },
            {
              'kind': 'EXTERNAL',
              'label': '/storage/emulated/0/Android/data',
              'path': '/storage/emulated/0/Android/data/com.tencent.mm',
              'size': 1024 * 1024,
              'count': 40,
              'indexed': true,
            },
          ],
          'subdirs': [
            {'name': 'cache', 'size': 1024 * 1024, 'count': 300, 'indexed': true},
            {'name': 'databases', 'size': null, 'count': null, 'indexed': false},
          ],
          'largest': [
            {
              'path': '/data/data/com.tencent.mm/databases/mm.sqlite',
              'size': 512 * 1024,
              'name': 'mm.sqlite',
            },
          ],
        },
        {
          'pkg': 'com.example.app',
          'totalSize': 2048,
          'roots': [
            {
              'kind': 'EXTERNAL',
              'label': '/storage/emulated/0/Android/data',
              'path': '/storage/emulated/0/Android/data/com.example.app',
              'size': 2048,
              'count': 2,
              'indexed': true,
            },
          ],
          'subdirs': [],
          'largest': [],
        },
      ],
    };

/// 同一结构，但没有 root：私有根只有「需要 root」。
Map<String, Object?> _noRootPayload() => {
      'rootAvailable': false,
      'packages': [
        {
          'pkg': 'com.example.app',
          'totalSize': null,
          'roots': [
            {
              'kind': 'PRIVATE',
              'label': '/data/data',
              'path': '/data/data/com.example.app',
              'size': null,
              'count': null,
              'indexed': false,
            },
          ],
          'subdirs': [],
          'largest': [],
        },
      ],
    };

void _mockEngine(Map<String, Object?> payload) {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_engine, (call) async {
    if (call.method == 'appDataProfiles') return payload;
    return null;
  });
}

void main() {
  group('lines', () {
    test('unknown values render 未知 and never zero', () {
      expect(appSizeLabel(null), '未知');
      expect(appSizeLabel(-1), '未知');
      expect(appSizeLabel('12'), '未知');
      expect(appSizeLabel(2048), '2.0 KB');
      expect(appCountLabel(null), '未知');
      expect(appCountLabel(3), '3 项');
    });

    test('the private root needs root instead of showing a size', () {
      final root = {
        'kind': 'PRIVATE',
        'label': '/data/data',
        'size': null,
        'count': null,
      };
      expect(appRootLine(root, rootAvailable: false), '/data/data：未知（需要 root）');
      expect(appRootLine(root, rootAvailable: true), '/data/data：未知（未知）');
    });

    test('subdirectories that are not indexed say so explicitly', () {
      expect(
        appSubdirLine({'name': 'databases', 'size': null, 'count': null, 'indexed': false}),
        'databases：未索引',
      );
      expect(
        appSubdirLine({'name': 'cache', 'size': 1024, 'count': 7, 'indexed': true}),
        'cache：1.0 KB（7 项）',
      );
    });

    test('summary keeps totals and marks a missing root permission', () {
      final entry = {
        'totalSize': 1024,
        'roots': [
          {'kind': 'PRIVATE', 'size': null},
          {'kind': 'EXTERNAL', 'size': 1024},
        ],
      };
      expect(
        appProfileSummary(entry, rootAvailable: false),
        '合计 1.0 KB · root 未授权 / 1.0 KB',
      );
      expect(
        appProfileSummary(entry, rootAvailable: true),
        '合计 1.0 KB · 未知 / 1.0 KB',
      );
    });

    test('the largest file line carries size and full path', () {
      expect(
        appLargestLine({'size': 512 * 1024, 'path': '/a/b/c.db'}),
        '512.0 KB  /a/b/c.db',
      );
    });
  });

  group('page', () {
    testWidgets('lists packages by size, expands details and toggles sorting', (tester) async {
      _mockEngine(_rootPayload());
      await tester.pumpWidget(MaterialApp(home: AppDataPage(rootAvailable: true)));
      await tester.pumpAndSettle();

      // 默认按大小：大的包在前。
      final first = find.text('com.tencent.mm');
      expect(first, findsOneWidget);
      expect(find.text('合计 3.0 MB · 2.0 MB / 1.0 MB'), findsOneWidget);

      // 展开后能看到三类根、子目录与最大文件。
      await tester.tap(first);
      await tester.pumpAndSettle();
      expect(find.text('/data/data：2.0 MB（900 项）'), findsOneWidget);
      expect(find.text('cache：1.0 MB（300 项）'), findsOneWidget);
      expect(find.text('databases：未索引'), findsOneWidget);
      expect(find.text('512.0 KB  /data/data/com.tencent.mm/databases/mm.sqlite'), findsOneWidget);

      // 排序切换成包名：com.example.app 排到前面。
      await tester.tap(find.byTooltip('排序方式'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按包名排序'));
      await tester.pumpAndSettle();
      final tiles = tester.widgetList<ExpansionTile>(find.byType(ExpansionTile)).toList();
      expect((tiles.first.title as Text?)?.data, 'com.example.app');

      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('without root the private root says it needs root', (tester) async {
      _mockEngine(_noRootPayload());
      await tester.pumpWidget(MaterialApp(home: AppDataPage(rootAvailable: false)));
      await tester.pumpAndSettle();
      expect(find.textContaining('未检测到 root'), findsOneWidget);
      await tester.tap(find.text('com.example.app'));
      await tester.pumpAndSettle();
      expect(find.text('/data/data：未知（需要 root）'), findsOneWidget);
      expect(find.text('最大的文件：索引里还没有（可能需要重建索引）'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('tapping a file returns its directory to the caller', (tester) async {
      _mockEngine(_rootPayload());
      String? popped;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              popped = await Navigator.push<String>(
                context,
                MaterialPageRoute(builder: (_) => const AppDataPage(rootAvailable: true)),
              );
            },
            child: const Text('open'),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('com.tencent.mm'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(
        '512.0 KB  /data/data/com.tencent.mm/databases/mm.sqlite',
      ));
      await tester.pumpAndSettle();
      expect(popped, '/data/data/com.tencent.mm/databases');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
