import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:viewfile/api/engine_api.dart';
import 'package:viewfile/pages/search_page.dart';

const _scan = MethodChannel('viewfile/scan');
const _engine = MethodChannel('viewfile/engine');
final _messenger =
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

Future<void> _emit(Map<String, Object?> event) =>
    _messenger.handlePlatformMessage(
      _scan.name,
      const StandardMethodCodec().encodeSuccessEnvelope(event),
      null,
    );

Map<String, Object> _file(String name) => {
  'name': name,
  'path': '/storage/emulated/0/Download/$name',
  'size': 1,
  'mtime': 1,
  'isDir': false,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    _messenger.setMockMethodCallHandler(_scan, null);
    _messenger.setMockMethodCallHandler(_engine, null);
  });

  test('watcher and hash listeners share one platform subscription', () async {
    final calls = <String>[];
    _messenger.setMockMethodCallHandler(_scan, (call) async {
      calls.add(call.method);
      return null;
    });
    final home = <Object?>[];
    final hash = <Object?>[];
    final homeSub = EngineApi().scanEvents().listen((e) => home.add(e['type']));
    final hashSub = EngineApi().scanEvents().listen((e) => hash.add(e['type']));
    await _emit({'type': 'hashProgress'});
    await hashSub.cancel();
    await _emit({'type': 'indexPublished', 'revision': 1});
    expect(calls, ['listen']);
    expect(hash, ['hashProgress']);
    expect(home, ['hashProgress', 'indexPublished']);
    await homeSub.cancel();
    expect(calls, ['listen', 'cancel']);
  });

  testWidgets('published revisions refresh empty and visible search results', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'searchScope': 0,
      'searchCategory': 'doc',
    });
    _messenger.setMockMethodCallHandler(_scan, (_) async => null);
    var queries = 0;
    final obsolete = Completer<List<Object?>>();
    final newest = Completer<List<Object?>>();
    _messenger.setMockMethodCallHandler(_engine, (call) async {
      switch (call.method) {
        case 'searchStart':
          final args = call.arguments as Map;
          expect(args['query'], 'report');
          expect(args['category'], 'doc');
          expect(args['scopes'], ['/storage/emulated/0/Download']);
          ++queries;
          return {'id': queries, 'total': queries == 1 ? 0 : 1};
        case 'searchPage':
          final args = call.arguments as Map;
          return switch (args['id']) {
            2 => [_file('report-first.txt')],
            3 => await obsolete.future,
            4 => await newest.future,
            _ => const [],
          };
        default:
          throw StateError(call.method);
      }
    });
    await tester.pumpWidget(
      const MaterialApp(
        home: SearchPage(
          initialDir: '/storage/emulated/0/Download',
          initialQuery: 'report',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('无匹配结果'), findsOneWidget);

    await _emit({'type': 'synced'});
    await tester.pumpAndSettle();
    expect(queries, 1);
    await _emit({'type': 'indexPublished', 'revision': 1, 'entries': 1});
    await tester.pumpAndSettle();
    expect(find.text('report-first.txt'), findsOneWidget);

    await _emit({'type': 'indexPublished', 'revision': 2, 'entries': 1});
    await tester.pumpAndSettle();
    expect(find.text('report-first.txt'), findsOneWidget);
    await _emit({'type': 'indexPublished', 'revision': 3, 'entries': 1});
    await tester.pumpAndSettle();
    await _emit({'type': 'indexPublished', 'revision': 2, 'entries': 1});
    await tester.pumpAndSettle();
    expect(queries, 4);

    obsolete.complete([_file('report-obsolete.txt')]);
    await tester.pumpAndSettle();
    expect(find.text('report-first.txt'), findsOneWidget);
    expect(find.text('report-obsolete.txt'), findsNothing);
    newest.complete([_file('report-newest.txt')]);
    await tester.pumpAndSettle();
    expect(find.text('report-newest.txt'), findsOneWidget);
    expect(find.text('report-first.txt'), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField).first).controller!.text,
      'report',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
  });
}
