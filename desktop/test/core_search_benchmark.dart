import 'dart:async';
import 'dart:io';

import 'package:viewfile_desktop/core/viewfile_core.dart';

// Run manually with dart run test/core_search_benchmark.dart.
Future<void> main() async {
  final rows = <int, DesktopEntry>{
    1: const DesktopEntry(1, 0, 'Android', true, 0, 0),
  };
  var next = 1002;
  for (var folder = 2; folder <= 1001; folder++) {
    rows[folder] = DesktopEntry(folder, 1, 'directory $folder', true, 0, 0);
    final fileCount = 1320 + (folder <= 181 ? 1 : 0);
    for (var file = 0; file < fileCount; file++) {
      rows[next] = DesktopEntry(
        next,
        folder,
        'report - $file - ${(file * folder) % 271}.txt',
        false,
        file,
        0,
      );
      next++;
    }
  }
  final index = DesktopIndex('benchmark', 1, rows);
  rows.clear();
  try {
    stdout.writeln(
      '${index.length} entries; only a 300-row page returns to the UI isolate.',
    );
    await _run(
      index,
      'cold path a',
      const DesktopSearch(query: 'a', target: 'path'),
    );
    await _run(
      index,
      'warm path an',
      const DesktopSearch(query: 'an', target: 'path'),
    );
    await _run(
      index,
      'warm path android',
      const DesktopSearch(query: 'android', target: 'path'),
    );
    await _run(
      index,
      'warm filename report',
      const DesktopSearch(query: 'report'),
    );
    final prior = index.searchPage(
      const DesktopSearch(query: 'a', target: 'path'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 3));
    final latest = index.searchPage(
      const DesktopSearch(query: 'does-not-exist'),
    );
    if (!(await prior).cancelled || (await latest).total != 0) {
      throw StateError('The latest query did not supersede the earlier one.');
    }
  } finally {
    index.disposeSearch();
  }
}

Future<void> _run(
  DesktopIndex index,
  String label,
  DesktopSearch search,
) async {
  final clock = Stopwatch()..start();
  final gaps = <int>[];
  var previous = 0;
  final timer = Timer.periodic(const Duration(milliseconds: 16), (_) {
    final now = clock.elapsedMicroseconds;
    gaps.add(now - previous);
    previous = now;
  });
  try {
    final result = await index.searchPage(search);
    final elapsed = clock.elapsedMilliseconds;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    gaps.sort();
    final worst = gaps.last / 1000;
    final p95 = gaps[(gaps.length * 0.95).floor()] / 1000;
    stdout.writeln(
      '$label: ${result.total} hits, ${result.rows.length} rows in ${elapsed}ms, '
      'timer gap worst ${worst.toStringAsFixed(1)}ms and p95 ${p95.toStringAsFixed(1)}ms',
    );
  } finally {
    timer.cancel();
  }
}
