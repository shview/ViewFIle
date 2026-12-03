import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';

const phone = DesktopDevice('serial', 'Phone', 'device');

class _FakeAdb extends DesktopAdb {
  _FakeAdb(this.port);
  final int port;
  late String token;
  int handoffs = 0;

  @override
  Future<void> handOff(DesktopDevice device, String token) async {
    this.token = token;
    handoffs++;
  }

  @override
  Future<int> openPort(DesktopDevice device) async => port;

  @override
  Future<void> closePort(DesktopDevice device, int port) async {}
}

class _InterruptedRecoveryAdb extends _FakeAdb {
  _InterruptedRecoveryAdb(super.port);

  static const recoveryPort = 1;
  final opening = Completer<void>();
  final allocatePort = Completer<void>();
  final removing = Completer<void>();
  final finishRemove = Completer<void>();
  final removed = <int>[];
  bool _attached = false;

  @override
  Future<int> openPort(DesktopDevice device) async {
    if (!_attached) {
      _attached = true;
      return port;
    }
    opening.complete();
    await allocatePort.future;
    return recoveryPort;
  }

  @override
  Future<void> closePort(DesktopDevice device, int port) async {
    if (port == recoveryPort) {
      removing.complete();
      await finishRemove.future;
    }
    removed.add(port);
  }
}

void main() {
  test('full, rename delta, no-op, and interrupted USB response', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    final adb = _FakeAdb(listener.port);
    final sync = DesktopSync(adb);
    addTearDown(sync.close);

    final requests = <Map<String, dynamic>>[];
    listener.listen((socket) async {
      try {
        final line = await socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
        final input = jsonDecode(line) as Map<String, dynamic>;
        requests.add(input);
        final count = requests.length;
        final mode = switch (count) {
          1 => 'full',
          2 || 4 => 'delta',
          _ => 'same',
        };
        final rows = <Object>[
          {
            'version': 1,
            'mode': mode,
            'epoch': 'fixture',
            'base': count == 1
                ? 0
                : count == 2
                ? 1
                : 2,
            'revision': count == 1
                ? 1
                : count == 4
                ? 3
                : 2,
            'entries': 2,
          },
          if (count == 1) ...[
            [1, 25, 'line\nleaf.bin', false, 7, 1700000000000],
            [25, 0, 'Origin', true, 0, 1700000000000],
          ],
          if (count == 2) ...[
            [25, 0, '新目录', true, 0, 1700000000000],
            [50],
          ],
          if (count == 4) [1],
          if (count != 4) {'done': true},
        ];
        socket.add(
          gzip.encode(
            utf8.encode(rows.map((item) => '${jsonEncode(item)}\n').join()),
          ),
        );
        await socket.flush();
        await socket.close();
      } catch (_) {
        socket.destroy();
      }
    });

    await sync.attach(phone);
    final full = await sync.poll();
    expect(full.mode, 'full', reason: full.message);
    expect(full.index!.pathOf(1), '/Origin/line\nleaf.bin');
    expect(requests.single, {'token': adb.token});
    final update = await sync.poll();
    expect(update.mode, 'delta', reason: update.message);
    expect(identical(update.index, full.index), isTrue);
    expect(update.index!.pathOf(1), '/新目录/line\nleaf.bin');
    expect(requests.last, {
      'token': adb.token,
      'epoch': 'fixture',
      'revision': 1,
      'waitMs': 1200,
    });
    expect((await sync.poll()).mode, 'same');
    expect((await sync.poll()).mode, 'error');
    expect(sync.index!.revision, 2);
    expect(sync.index!.length, 2);
    expect(sync.index!.pathOf(1), '/新目录/line\nleaf.bin');
    await sync.close();
    expect((await sync.poll()).index, same(full.index));
  });

  test('phone-side lease is rearmed after rejected connections', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    final adb = _FakeAdb(listener.port);
    final sync = DesktopSync(adb);
    addTearDown(sync.close);
    var rejected = 0;
    listener.listen((socket) async {
      await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      if (++rejected > 2) {
        socket.add(
          gzip.encode(
            utf8.encode(
              '{"version":1,"mode":"full","epoch":"restored","revision":1,"base":0,"entries":0}\n'
              '{"done":true}\n',
            ),
          ),
        );
        await socket.flush();
      }
      await socket.close();
    });
    await sync.attach(phone);
    expect((await sync.poll()).mode, 'error');
    expect((await sync.poll()).mode, 'error');
    expect(adb.handoffs, 2);
    expect((await sync.poll()).mode, 'full');
  });

  test('close waits for a late forwarding port from lease recovery', () async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(listener.close);
    final adb = _InterruptedRecoveryAdb(listener.port);
    final sync = DesktopSync(adb);
    listener.listen((socket) async {
      await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first;
      await socket.close();
    });
    await sync.attach(phone);
    expect((await sync.poll()).mode, 'error');
    final recovering = sync.poll();
    await adb.opening.future;

    var closed = false;
    final closing = sync.close().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    expect(adb.removed, [listener.port]);

    adb.allocatePort.complete();
    await adb.removing.future;
    expect(closed, isFalse);
    adb.finishRemove.complete();
    await closing;
    await recovering;
    expect(adb.removed, [listener.port, _InterruptedRecoveryAdb.recoveryPort]);
    expect(sync.device, isNull);
  });

  test('invalid delta leaves the tree unchanged', () {
    final folder = DesktopEntry(1, 0, 'folder', true, 0, 0);
    final file = DesktopEntry(2, 1, 'file', false, 7, 0);
    final model = DesktopIndex('e', 1, {1: folder, 2: file});
    expect(() => model.apply(2, 1, {1: null}), throwsFormatException);
    expect(model.revision, 1);
    expect(model.pathOf(2), '/folder/file');
    expect(
      () =>
          model.apply(2, 3, {3: const DesktopEntry(3, 1, 'file', false, 7, 0)}),
      throwsFormatException,
    );
    expect(model.length, 2);
  });

  test(
    'portable snapshots, old WPF read, size drill-down, diff and bookmarks',
    () async {
      final scratch = await Directory.systemTemp.createTemp('vf-desktop-test-');
      addTearDown(() => scratch.delete(recursive: true));
      final store = DesktopSnapshotStore(directory: scratch.path);
      final model = DesktopIndex('e', 1, const {
        1: DesktopEntry(1, 0, 'Download', true, 0, 0),
        2: DesktopEntry(2, 1, 'direct', false, 10, 1000),
        3: DesktopEntry(3, 1, 'sub', true, 0, 0),
        4: DesktopEntry(4, 3, 'leaf.bin', false, 7, 2000),
      });
      final summary = await store.save(model, phone);
      expect(summary.bytes, 17);
      model.apply(2, 4, const {
        2: DesktopEntry(2, 1, 'direct', false, 8, 2000),
        4: null,
        5: DesktopEntry(5, 3, 'new.txt', false, 3, 2000),
      });
      final first = await store.open(summary.path);
      final second = await store.open((await store.save(model, phone)).path);
      expect(await store.list(), hasLength(2));
      final before = await first.index.space(1);
      expect(before.total, 17);
      expect(before.direct, 10);
      expect(before.children.single.total, 7);
      expect((await first.index.space(3)).parentTotal, 17);
      final changes = await DesktopSnapshot.compare(first, second);
      expect(changes.map((row) => '${row.kind} ${row.path}'), [
        'changed /Download/direct',
        'removed /Download/sub/leaf.bin',
        'added /Download/sub/new.txt',
      ]);
      final result = await first.index.search(
        const DesktopSearch(
          query: 'leaf',
          folderId: 1,
          type: 'file',
          minimumBytes: 1,
        ),
      );
      expect(result.single.id, 4);

      final legacy = File('${scratch.path}${Platform.pathSeparator}old.vfsnap');
      final header = {
        'version': 1,
        'serial': 'serial',
        'model': 'Phone',
        'name': 'Old',
        'created': '2026-01-01T00:00:00Z',
        'entries': 2,
        'bytes': 7,
        'scope': {'root': '/storage/emulated/0'},
      };
      await legacy.writeAsBytes(
        gzip.encode(
          utf8.encode(
            [
              header,
              {
                'path': '/storage/emulated/0',
                'directory': true,
                'bytes': 0,
                'modified': 0,
              },
              {
                'path': '/storage/emulated/0/leaf.bin',
                'directory': false,
                'bytes': 7,
                'modified': 123,
              },
            ].map((row) => '${jsonEncode(row)}\n').join(),
          ),
        ),
      );
      final imported = await store.importFile(legacy.path);
      final opened = await store.open(imported.path);
      expect(opened.summary.rootPath, '/storage/emulated/0');
      final legacyLeaf = opened.index.idOfPath('/storage/emulated/0/leaf.bin')!;
      expect(opened.index.entries[legacyLeaf]!.mtimeMs, 123000);
      expect(await store.list(), hasLength(3));

      await store.saveBookmarks(const [
        DesktopBookmark(name: '例子', query: '.bin'),
      ]);
      expect((await store.loadBookmarks()).single.query, '.bin');
    },
  );
}
