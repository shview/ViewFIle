import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

/// 快照读取的两道闸：体积/条目上限，以及可取消。参照上层手写的 `_readSnapshot`。
void main() {
  late Directory temp;
  late DesktopDevice device;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('viewfile-snapshot-limits-');
    device = const DesktopDevice('SERIAL-A', '示例手机', 'device');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  /// 造一份真实格式的快照：根目录 + [files] 个文件，名字带一段可压缩的重复内容。
  Future<File> saveSnapshot(
    DesktopSnapshotStore store, {
    required int files,
    String name = '样本',
  }) async {
    final rows = <int, DesktopEntry>{1: const DesktopEntry(1, 0, 'root', true, 0, 0)};
    for (var i = 0; i < files; i++) {
      final id = i + 2;
      rows[id] = DesktopEntry(
        id,
        1,
        '文件-${i.toString().padLeft(4, '0')}-照片.jpg',
        false,
        1024 + i,
        1700000000000 + i,
      );
    }
    final index = DesktopIndex('epoch-1', 1, rows);
    final summary = await store.save(index, device, name: name);
    return File(summary.path);
  }

  test('超过文件上限的快照被拒绝，报错说清上限与体积', () async {
    final writer = DesktopSnapshotStore(directory: temp.path);
    final file = await saveSnapshot(writer, files: 400);
    final size = await file.length();
    expect(size, greaterThan(1024), reason: '样例要真的比上限大');

    final reader = DesktopSnapshotStore(
      directory: temp.path,
      limits: const SnapshotLimits(maxFileBytes: 1024),
    );
    await expectLater(
      reader.open(file.path),
      throwsA(
        isA<SnapshotTooLargeException>().having(
          (error) => error.message,
          'message',
          allOf(contains('超过上限'), contains('KB'), contains('已拒绝读取')),
        ),
      ),
    );
  });

  test('条目数超过上限的快照被拒绝（不再解压后面的行）', () async {
    final writer = DesktopSnapshotStore(directory: temp.path);
    final file = await saveSnapshot(writer, files: 50);
    final reader = DesktopSnapshotStore(
      directory: temp.path,
      limits: const SnapshotLimits(maxEntries: 10),
    );
    await expectLater(
      reader.open(file.path),
      throwsA(
        isA<SnapshotTooLargeException>().having(
          (error) => error.message,
          'message',
          allOf(contains('51 个条目'), contains('上限 10')),
        ),
      ),
    );
  });

  test('刚好在上限之内的快照能正常打开', () async {
    final writer = DesktopSnapshotStore(directory: temp.path);
    final file = await saveSnapshot(writer, files: 120);
    final size = await file.length();
    final reader = DesktopSnapshotStore(
      directory: temp.path,
      limits: SnapshotLimits(maxFileBytes: size + 1, maxEntries: 121),
    );
    final snapshot = await reader.open(file.path);
    expect(snapshot.summary.entries, 121);
    expect(snapshot.summary.name, '样本');
    expect(snapshot.index.entries.length, 121);
    expect(snapshot.index.pathOf(2), '/root/文件-0000-照片.jpg');
  });

  test('解析中途取消会中止，并且不留下半份结果', () async {
    final writer = DesktopSnapshotStore(directory: temp.path);
    // 两万行：一次事件循环里读不完，取消才有机会在解析中途生效。
    final file = await saveSnapshot(writer, files: 20000);
    final reader = DesktopSnapshotStore(directory: temp.path);

    final cancellation = SnapshotCancellation();
    final pending = reader.open(file.path, cancellation: cancellation);
    await Future<void>.delayed(Duration.zero);
    cancellation.cancel();
    await expectLater(pending, throwsA(isA<SnapshotCancelledException>()));
    expect(cancellation.isCancelled, isTrue);

    // 同一份文件重新读一次应当完整：取消没有污染任何共享状态。
    final snapshot = await reader.open(file.path);
    expect(snapshot.index.entries.length, 20001);
  });

  test('已经取消的令牌在开始前就拒绝，不会去碰文件', () async {
    final reader = DesktopSnapshotStore(directory: temp.path);
    final cancellation = SnapshotCancellation()..cancel();
    await expectLater(
      reader.open('${temp.path}${Platform.pathSeparator}不存在.vfsnap', cancellation: cancellation),
      throwsA(isA<SnapshotCancelledException>()),
    );
  });

  test('快照比对给出新增、删除与修改（分片版结果与原来一致）', () async {
    Future<DesktopSnapshot> build(
      List<(String, bool, int, int)> rows, String serial,
    ) async {
      final map = <int, DesktopEntry>{
        1: const DesktopEntry(1, 0, 'root', true, 0, 0),
      };
      var id = 2;
      for (final (name, isDir, size, mtime) in rows) {
        map[id] = DesktopEntry(id, 1, name, isDir, size, mtime);
        id++;
      }
      final index = DesktopIndex('epoch-1', 1, map);
      final summary = DesktopSnapshotSummary(
        path: 'memory',
        name: '样本',
        serial: serial,
        model: '示例手机',
        created: DateTime.utc(2026, 12, 19),
        entries: map.length,
        bytes: 0,
      );
      return DesktopSnapshot(summary, index);
    }

    final before = await build(const [
      ('留下.txt', false, 10, 1),
      ('删掉.txt', false, 20, 1),
      ('改过.txt', false, 30, 1),
    ], 'SERIAL-A');
    final after = await build(const [
      ('留下.txt', false, 10, 1),
      ('改过.txt', false, 31, 2),
      ('新来.txt', false, 40, 1),
    ], 'SERIAL-A');

    final changes = await DesktopSnapshot.compare(before, after);
    final kinds = {for (final change in changes) change.path: change.kind};
    expect(kinds['/root/留下.txt'], isNull, reason: '没变的不进结果');
    expect(kinds['/root/删掉.txt'], 'removed');
    expect(kinds['/root/改过.txt'], 'changed');
    expect(kinds['/root/新来.txt'], 'added');
    expect(
      changes.map((change) => change.path).toList(),
      orderedEquals(['/root/删掉.txt', '/root/改过.txt', '/root/新来.txt']),
    );
  });
}
