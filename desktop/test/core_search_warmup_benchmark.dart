import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

// Run manually with flutter test test/core_search_warmup_benchmark.dart.
// 三十二万行左右的索引上，第一条范围大的搜索要多久：索引一到就搜（冷），
// 和后台预排完成后再搜（热）。查询词与真机 Perf-Live 保持一致。
void main() {
  test(
    'first dense search, cold and warmed',
    () async {
      for (final warm in [false, true]) {
        final index = _index();
        try {
          if (warm) {
            // 打开文件页时的第一次列表就会把搜索线程拉起来；这里用一条窄查询代替，
            // 然后等后台预排做完。
            await index.searchPage(const DesktopSearch(query: 'zzq-no-such-file'));
            await Future<void>.delayed(const Duration(seconds: 10));
          }
          await _run(
            index,
            warm ? 'warm  first "a"' : 'cold  first "a"',
            const DesktopSearch(query: 'a'),
          );
          for (final query in ['pdf', 'jpg', 'Android', 'Download', 'nomatch-zzqx']) {
            final samples = <int>[];
            for (var round = 0; round < 5; round++) {
              // 同一个查询原样重发会命中结果缓存；首尾空白不改变匹配，但算另一个查询。
              const padding = [' ', '  ', ' ', '  ', ''];
              samples.add(
                await _run(
                  index,
                  null,
                  DesktopSearch(query: '${padding[round]}$query${padding[4 - round]}'),
                  limit: 20,
                ),
              );
            }
            samples.sort();
            // ignore: avoid_print
            print('       "$query": median ${samples[2]}ms, max ${samples.last}ms');
          }
        } finally {
          index.disposeSearch();
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );
}

DesktopIndex _index() {
  const files = 320000;
  const folders = 1000;
  const kinds = ['report', 'photo', '文档', 'video', 'note', 'audio', 'Android'];
  const extensions = ['txt', 'jpg', 'pdf', 'mkv', 'apk'];
  final rows = <int, DesktopEntry>{
    1: const DesktopEntry(1, 0, 'Android', true, 0, 0),
  };
  for (var folder = 2; folder <= folders + 1; folder++) {
    rows[folder] = DesktopEntry(folder, 1, 'directory $folder', true, 0, 0);
  }
  for (var i = 0; i < files; i++) {
    final id = folders + 2 + i;
    rows[id] = DesktopEntry(
      id,
      2 + i % folders,
      '${kinds[i % kinds.length]} $i ${i % 997}.${extensions[i % extensions.length]}',
      false,
      i,
      0,
    );
  }
  return DesktopIndex('benchmark', 1, rows);
}

Future<int> _run(
  DesktopIndex index,
  String? label,
  DesktopSearch search, {
  int limit = 300,
}) async {
  final clock = Stopwatch()..start();
  final result = await index.searchPage(search, limit: limit);
  final elapsed = clock.elapsedMilliseconds;
  if (label != null) {
    // ignore: avoid_print
    print('$label: ${result.total} hits, $limit rows in ${elapsed}ms');
  }
  return elapsed;
}
