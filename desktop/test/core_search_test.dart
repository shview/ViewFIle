import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

void main() {
  final early = DateTime(2024, 6, 2).millisecondsSinceEpoch;
  final late = DateTime(2024, 6, 22).millisecondsSinceEpoch;

  DesktopIndex fixture() {
    final index = DesktopIndex('search-fixture', 1, {
      1: const DesktopEntry(1, 0, 'Android', true, 0, 0),
      2: DesktopEntry(2, 1, 'My Notes.txt', false, 1100, early),
      3: DesktopEntry(3, 1, 'MY Notes.PDF', false, 600, late),
      4: DesktopEntry(4, 0, '.secret.png', false, 1400, late),
      5: DesktopEntry(5, 0, 'video.mkv', false, 2100, early),
      6: DesktopEntry(6, 0, 'other.TxT', false, 3250, early),
      7: const DesktopEntry(7, 1, 'Nested', true, 0, 0),
      8: DesktopEntry(8, 7, 'leaf.txt', false, 50, early),
    });
    addTearDown(index.disposeSearch);
    return index;
  }

  test(
    'advanced search matches Android ranges and supports grouped expressions',
    () async {
      final index = fixture();
      final group = await index.searchPage(
        const DesktopSearch(
          query: '("my notes" OR leaf) AND NOT ext:pdf type:file',
        ),
      );
      expect(group.rows.map((row) => row.id), [8, 2]);
      expect(
        (await index.searchPage(
          const DesktopSearch(
            query: '"My Notes" case:yes >=1kb <=2kb >=2024/06 <2024-07',
          ),
        )).rows.single.id,
        2,
      );
      expect(
        (await index.searchPage(
          const DesktopSearch(query: '1kb..2kb ext:txt,png hidden:yes'),
        )).rows.map((row) => row.id),
        [4, 2],
      );
      expect(
        (await index.searchPage(
          const DesktopSearch(query: 'path:"/Android/Nested" type:file'),
        )).rows.single.id,
        8,
      );
      expect(
        (await index.searchPage(
          const DesktopSearch(query: 'hidden:only type:image'),
        )).rows.single.id,
        4,
      );
      expect(
        (await index.searchPage(const DesktopSearch(category: 'image'))).total,
        0,
      );
      await expectLater(
        index.searchPage(const DesktopSearch(query: 'doc OR ("unterminated')),
        throwsFormatException,
      );
      await expectLater(
        index.searchPage(const DesktopSearch(query: '>2024-02-30')),
        throwsFormatException,
      );
    },
  );

  test(
    'pages, sort and scope avoid materializing every hit in the caller',
    () async {
      final index = fixture();
      const query = DesktopSearch(
        folderId: 1,
        type: 'file',
        sort: 'size',
        descending: false,
      );
      final first = await index.searchPage(query, limit: 2);
      expect(first.total, 3);
      expect(first.rows.map((row) => row.id), [8, 3]);
      expect(first.hasMore, isTrue);
      final second = await index.searchPage(query, offset: 2, limit: 2);
      expect(second.total, 3);
      expect(second.offset, 2);
      expect(second.rows.single.id, 2);
      expect(second.hasMore, isFalse);
      expect(
        (await index.searchPage(
          const DesktopSearch(folderId: 1, recursive: false, type: 'file'),
        )).total,
        2,
      );
    },
  );

  test(
    'latest query wins and validated deltas invalidate paged results',
    () async {
      final index = fixture();
      final first = index.searchPage(const DesktopSearch(query: 'notes'));
      final second = index.searchPage(const DesktopSearch(query: 'leaf'));
      expect((await first).cancelled, isTrue);
      expect((await second).rows.single.id, 8);

      index.apply(2, 8, const {
        7: DesktopEntry(7, 1, 'Nested', true, 0, 0),
        25: null,
      });
      expect(index.contentRevision, 1);
      final stale = index.searchPage(const DesktopSearch(query: 'path:Nested'));
      index.apply(3, 8, const {7: DesktopEntry(7, 1, 'Renamed', true, 0, 0)});
      expect((await stale).cancelled, isFalse);
      expect(
        (await index.searchPage(
          const DesktopSearch(query: 'path:Nested'),
        )).total,
        0,
      );
      expect(
        (await index.searchPage(
          const DesktopSearch(query: 'path:Renamed type:file'),
        )).rows.single.id,
        8,
      );
      index.disposeSearch();
      expect(
        (await index.searchPage(const DesktopSearch(query: 'leaf'))).total,
        1,
      );
    },
  );

  test('continuous real deltas do not starve an in-flight search', () async {
    const count = 75000;
    final index = DesktopIndex('live', 1, {
      for (var id = 1; id <= count; id++)
        id: DesktopEntry(id, 0, 'document-$id.txt', false, id, 0),
    });
    addTearDown(index.disposeSearch);
    await index.searchPage(const DesktopSearch(query: 'warmup misses'));
    var revision = 1;
    final updates = Timer.periodic(const Duration(milliseconds: 1), (_) {
      revision++;
      index.apply(revision, count - 1, {
        if (revision == 2) 1: null,
        count: DesktopEntry(
          count,
          0,
          'document-$count.txt',
          false,
          count,
          revision,
        ),
      });
    });
    addTearDown(updates.cancel);
    final result = await index.searchPage(
      const DesktopSearch(query: 'document', sort: 'size', descending: false),
      limit: 50,
    );
    updates.cancel();
    expect(revision, greaterThan(2));
    expect(result.cancelled, isFalse);
    expect(result.rows.any((row) => row.id == 1), isFalse);
    expect(result.total, anyOf(count - 1, count));
    final fresh = await index.searchPage(
      const DesktopSearch(query: 'document', sort: 'size', descending: false),
      limit: 50,
    );
    expect(fresh.stale, isFalse);
    expect(fresh.total, count - 1);
  });

  test('dense searches stay correct while the name order is warmed', () async {
    // 六万行，过了后台预排的门槛。第一条搜索紧跟在索引送达之后发出，
    // 此时后台正在折叠名字；它要让路，处理完查询再续上。
    const count = 60000;
    final index = DesktopIndex('warm', 1, {
      for (var id = 1; id <= count; id++)
        id: DesktopEntry(
          id,
          0,
          'File-${(id * 7919) % count}-$id.TXT',
          false,
          id,
          0,
        ),
    });
    addTearDown(index.disposeSearch);
    int byName(int a, int b) {
      final order = index.entries[a]!.name.toLowerCase().compareTo(
        index.entries[b]!.name.toLowerCase(),
      );
      return order != 0 ? order : a.compareTo(b);
    }

    final expected = index.entries.keys.toList()..sort(byName);
    const dense = DesktopSearch(query: 'file-');
    final first = await index.searchPage(dense, limit: 40);
    expect(first.total, count);
    expect(first.rows.map((row) => row.id), expected.take(40));

    // 等后台预排结束再查：升序、降序都和第一次一致。
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final again = await index.searchPage(dense, limit: 40);
    expect(again.rows.map((row) => row.id), expected.take(40));
    final newest = await index.searchPage(
      const DesktopSearch(query: 'file-', descending: true),
      limit: 40,
    );
    expect(newest.rows.map((row) => row.id), expected.reversed.take(40));

    // 预排之后来了增量：排好的顺序作废，重建后的结果照样正确。
    index.apply(2, count, const {
      5: DesktopEntry(5, 0, 'AAA-new.txt', false, 5, 0),
    });
    final remaining = index.entries.keys.where((id) => id != 5).toList()
      ..sort(byName);
    final afterDelta = await index.searchPage(dense, limit: 40);
    expect(afterDelta.total, count - 1);
    expect(afterDelta.rows.map((row) => row.id), remaining.take(40));
    expect(
      (await index.searchPage(
        const DesktopSearch(query: 'aaa-new'),
        limit: 40,
      )).rows.single.id,
      5,
    );
  });

  test('new bookmark fields roundtrip and old bookmarks still load', () {
    const before = DesktopBookmark(
      name: 'scan',
      category: 'doc',
      maximumBytes: 2000,
      fromMs: 1,
      beforeMs: 10,
      showHidden: true,
      caseSensitive: true,
      descending: true,
      target: 'path',
    );
    final after = DesktopBookmark.fromJson(before.toJson());
    expect(after.toJson(), before.toJson());
    final legacy = DesktopBookmark.fromJson({
      'name': 'previous',
      'folder': '/data',
      'size': '2 MB',
      'query': 'abc',
    });
    expect(legacy.path, '/data');
    expect(legacy.minimumBytes, 2 * 1024 * 1024);
    expect(legacy.showHidden, isTrue);
    expect(legacy.target, 'path');
  });
}
