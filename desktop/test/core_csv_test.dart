import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

void main() {
  late Directory scratch;

  setUp(() async {
    scratch = await Directory.systemTemp.createTemp('viewfile-csv-');
  });
  tearDown(() async => scratch.delete(recursive: true));

  File output(String name) =>
      File('${scratch.path}${Platform.pathSeparator}$name');

  test('search CSV exports beyond 1000 and pins the live tree', () async {
    const special = '甲,"乙"\r\n丙.txt';
    final index = DesktopIndex('csv', 1, {
      1: const DesktopEntry(1, 0, '下载', true, 0, 0),
      2: const DesktopEntry(2, 1, special, false, 1, 1000),
      for (var i = 3; i <= 1202; i++)
        i: DesktopEntry(i, 1, 'row-$i.txt', false, i, 0),
      1203: const DesktopEntry(1203, 1, 'skip.bin', false, 123, 0),
    });
    final file = output('search.csv');
    final result = exportSearchCsv(
      index,
      const DesktopSearch(query: 'ext:txt', sort: 'size', descending: false),
      file.path,
    );
    index.apply(2, 1202, const {
      1: DesktopEntry(1, 0, 'new-name', true, 0, 0),
      2: null,
    });
    expect(await result, 1201);
    final bytes = await file.readAsBytes();
    expect(bytes.take(3), [0xef, 0xbb, 0xbf]);
    final content = utf8.decode(bytes.sublist(3));
    expect(content, startsWith('名称,路径,类型,大小(字节),修改时间\r\n'));
    expect(
      content,
      contains(
        '"甲,""乙""\r\n丙.txt","/下载/甲,""乙""\r\n丙.txt",文件,1,1970-01-01T00:00:01.000Z\r\n',
      ),
    );
    expect(content, endsWith('row-1202.txt,/下载/row-1202.txt,文件,1202,\r\n'));
    expect(content, isNot(contains('new-name')));
    expect(content, isNot(contains('skip.bin')));
  });

  test(
    'formula-leading text is quoted as text, preserving paths and sizes',
    () async {
      final index = DesktopIndex('csv', 1, const {
        1: DesktopEntry(1, 0, 'docs', true, 0, 0),
        2: DesktopEntry(2, 1, '=1+2', false, 11, 0),
        3: DesktopEntry(3, 1, ' +SUM(1,2)', false, 12, 0),
        4: DesktopEntry(4, 1, '\u0001\u200b\t-7', false, 13, 0),
        5: DesktopEntry(5, 1, '@test', false, 14, 0),
        6: DesktopEntry(6, 1, 'report + extras', false, 15, 0),
      });
      final file = output('formula.csv');
      expect(
        await exportSearchCsv(
          index,
          const DesktopSearch(type: 'file'),
          file.path,
        ),
        5,
      );
      final content = await file.readAsString();
      expect(content, contains("'=1+2,/docs/=1+2,文件,11,\r\n"));
      expect(content, contains('"\' +SUM(1,2)","/docs/ +SUM(1,2)",文件,12,\r\n'));
      expect(
        content,
        contains("'\u0001\u200b\t-7,/docs/\u0001\u200b\t-7,文件,13,\r\n"),
      );
      expect(content, contains("'@test,/docs/@test,文件,14,\r\n"));
      expect(
        content,
        contains('report + extras,/docs/report + extras,文件,15,\r\n'),
      );
    },
  );

  test('comparison CSV preserves added, removed and modified metadata', () async {
    const before = DesktopEntry(1, 0, 'old', false, 7, 1000);
    const after = DesktopEntry(2, 0, 'new', false, 9, 2000);
    final file = output('diff.csv');
    await file.writeAsString('old content');
    final count = await exportSnapshotDiffCsv(const [
      DesktopChange('added', '/add', null, after),
      DesktopChange('removed', '/missing,"a"', before, null),
      DesktopChange('changed', '/existing', before, after),
    ], file.path);
    expect(count, 3);
    final bytes = await file.readAsBytes();
    expect(bytes.take(3), [0xef, 0xbb, 0xbf]);
    final content = utf8.decode(bytes.sublist(3));
    expect(content, contains('新增,/add,,文件,,9,,1970-01-01T00:00:02.000Z\r\n'));
    expect(
      content,
      contains('删除,"/missing,""a""",文件,,7,,1970-01-01T00:00:01.000Z,\r\n'),
    );
    expect(
      content,
      contains(
        '修改,/existing,文件,文件,7,9,1970-01-01T00:00:01.000Z,1970-01-01T00:00:02.000Z\r\n',
      ),
    );
    expect(await scratch.list().map((file) => file.path).toList(), [file.path]);
  });

  test('failed or canceled export preserves previous destination', () async {
    final file = output('old.csv');
    await file.writeAsString('concerned original');
    final model = DesktopIndex('csv', 1, const {
      1: DesktopEntry(1, 0, 'row', false, 5, 0),
    });
    await expectLater(
      exportSearchCsv(
        model,
        const DesktopSearch(query: '("invalid'),
        file.path,
      ),
      throwsFormatException,
    );
    expect(await file.readAsString(), 'concerned original');
    var cancelled = false;
    await expectLater(
      exportSearchCsv(
        model,
        const DesktopSearch(),
        file.path,
        isCancelled: () => cancelled,
        onProgress: (_, _) => cancelled = true,
      ),
      throwsA(isA<DesktopCsvExportCancelled>()),
    );
    expect(await file.readAsString(), 'concerned original');
    expect(await scratch.list().map((file) => file.path).toList(), [file.path]);
  });
}
