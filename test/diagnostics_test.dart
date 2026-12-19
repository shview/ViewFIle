import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viewfile/pages/diagnostics_section.dart';
import 'package:viewfile/pages/settings_page.dart';
import 'package:viewfile/utils/diagnostics_lines.dart';

const _engine = MethodChannel('viewfile/engine');

/// 一份「一切正常」的引擎快照，字段名与 `Engine.diagnostics()` 一致。
Map<String, Object?> _normal([Map<String, Object?>? watcher]) => {
      'entries': 442906,
      'live': 442906,
      'base': 442906,
      'tail': 0,
      'tombstones': 128,
      'indexRevision': 1204,
      'generation': 1,
      'staleMs': 0,
      'lastFoldMs': 1234,
      'loadMs': 1114,
      'syncTotal': 1204,
      'syncRunning': false,
      'lastSyncMs': 320,
      'lastSyncLane': 'shared',
      'lastSyncComplete': true,
      'pendingExact': 12,
      'watcher': watcher ??
          {
            'mode': 'inotify',
            'watchedDirs': 32768,
            'installedDirs': 32764,
            'fanUnavailable': true,
            'fallbackPoll': true,
            'mediaObserver': true,
          },
      'desktop': true,
      'tier': 'ROOT',
      'root': true,
      'lastScanMs': 28000,
    };

void main() {
  group('diagnosticsLines', () {
    test('renders a complete snapshot into six readable lines', () {
      final lines = diagnosticsLines(_normal());
      expect(lines.length, 6);
      expect(lines[0], '索引：活 44.3 万 / base 44.3 万 / 尾部 0 / 墓碑 128');
      expect(lines[1], '代际：revision 1204 · generation 1 · 未置脏');
      expect(lines[2], '折叠：上次 1.2 秒（载入 1.1 秒）');
      expect(lines[3], '同步：共 1204 次，上次 320 毫秒（shared，完成）');
      expect(lines[4], contains('监听：inotify 逐目录'));
      expect(lines[4], contains('32768/32764 目录'));
      expect(lines[4], contains('fanotify 不可用'));
      expect(lines[4], contains('待办 12 个目录'));
      expect(lines[5], contains('层级 ROOT'));
      expect(lines[5], contains('root 已授权'));
      expect(lines[5], contains('桌面端 已连接'));
    });

    test('missing and malformed fields become 未知 instead of made-up numbers', () {
      final lines = diagnosticsLines({
        'live': null,
        'base': 'not-a-number',
        'tail': 3, // 字符串以外的正常数字混进来也不该崩
        'staleMs': 4200,
        'syncTotal': null,
        'lastSyncMs': null,
        'lastSyncLane': '',
        'lastSyncComplete': null,
        'pendingExact': 0,
        'watcher': 'broken', // 不是 map
        'desktop': null,
        'tier': null,
        'root': null,
      });
      expect(lines.length, 6);
      expect(lines[0], contains('活 未知'));
      expect(lines[0], contains('base 未知'));
      expect(lines[1], contains('已置脏 4.2 秒'));
      expect(lines[3], contains('共 未知 次'));
      expect(lines[3], contains('上次 未知'));
      expect(lines[4], contains('监听：未知'));
      expect(lines[5], contains('层级 未知'));
      expect(lines[5], contains('root 未知'));
      expect(lines[5], contains('桌面端 未知'));
      // 待办为 0 时不追加那段噪音
      expect(lines[4], isNot(contains('待办')));
    });
  });

  testWidgets('the diagnostics section renders lines and refreshes on demand', (tester) async {
    var loads = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: DiagnosticsSection(load: () async {
          loads++;
          return _normal();
        }),
      ),
    ));
    await tester.pumpAndSettle();
    expect(loads, 1);
    expect(find.text('诊断信息'), findsOneWidget);
    expect(find.textContaining('索引：活 44.3 万'), findsOneWidget);
    expect(find.textContaining('只读快照'), findsOneWidget);

    await tester.tap(find.text('刷新'));
    await tester.pumpAndSettle();
    expect(loads, 2);
  });

  testWidgets('the settings page carries the section and shows the engine snapshot',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_engine, (call) async {
      switch (call.method) {
        case 'hasPermission':
          return true;
        case 'hasRoot':
          return true;
        case 'hasShizuku':
          return false;
        case 'shizukuBinderAlive':
          return false;
        case 'stats':
          return {'dbBytes': 12345678};
        case 'diagnostics':
          return _normal();
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_engine, null));

    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    // 底部的诊断小节一开始在视口外，ListView 还没把它挂上去：先往下拖到它出现。
    // 底部的诊断小节一开始在视口外，ListView 还没把它挂上去：手动往下拖到它出现。
    for (var i = 0; i < 16 && find.text('诊断信息').evaluate().isEmpty; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pumpAndSettle();
    }    expect(find.text('诊断信息'), findsOneWidget);
    expect(find.textContaining('索引：活 44.3 万'), findsOneWidget);
    expect(find.textContaining('监听：inotify'), findsOneWidget);
  });
  // 路径诊断（第二步）的测试
  _pathDiagnosisTests();
}
Map<String, Object?> _diagnosis(String verdict,
        {bool exists = true, bool readable = true, bool isDir = false,
        bool inIndex = false, bool parentInIndex = true,
        bool withinScope = true, String path = '/storage/emulated/0/Download/a.pdf',
        String hint = ''}) =>
    {
      'path': path,
      'verdict': verdict,
      'hint': hint,
      'exists': exists,
      'isDir': isDir,
      'readable': readable,
      'inIndex': inIndex,
      'parentInIndex': parentInIndex,
      'withinScope': withinScope,
      'depthKnown': false,
    };

void _pathDiagnosisTests() {
  group('diagnosisLines', () {
    test('an indexed directory reads as indexed with the facts spelled out', () {
      final lines = diagnosisLines(_diagnosis('indexed',
          path: '/storage/emulated/0/Download', isDir: true, inIndex: true,
          hint: '在索引里（目录行存在）'));
      expect(lines.first, '结论：在索引里（/storage/emulated/0/Download）');
      expect(lines[1], '存在 是 · 可读 是 · 类型 目录');
      expect(lines[2], '在索引 是 · 父目录 在索引 · 范围规则 通过');
      expect(lines.any((l) => l.startsWith('深度：未判定')), isTrue);
      expect(lines.last, '提示：在索引里（目录行存在）');
    });

    test('an excluded path shows the rule and keeps 未知 for missing fields', () {
      final lines = diagnosisLines({
        'verdict': 'excluded',
        'hint': '扩展名已在排除列表：tmp',
        'path': '/storage/emulated/0/a.tmp',
        'withinScope': false,
      });
      expect(lines.first, startsWith('结论：被索引范围排除'));
      expect(lines[1], '存在 未知 · 可读 未知 · 类型 未知');
      expect(lines[2], contains('范围规则 排除'));
      expect(lines.last, '提示：扩展名已在排除列表：tmp');
    });
  });

  testWidgets('the section diagnoses a typed path on demand', (tester) async {
    final asked = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: DiagnosticsSection(
          load: () async => _normal(),
          diagnose: (path) async {
            asked.add(path);
            return _diagnosis('parent_indexed', path: path,
                hint: '父目录在索引里；文件随父目录的列举进索引');
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '/storage/emulated/0/Download/a.pdf');
    await tester.tap(find.byTooltip('诊断'));
    await tester.pumpAndSettle();

    expect(asked, ['/storage/emulated/0/Download/a.pdf']);
    expect(find.textContaining('结论：父目录在索引里'), findsOneWidget);
    expect(find.textContaining('提示：父目录在索引里'), findsOneWidget);
  });
}
