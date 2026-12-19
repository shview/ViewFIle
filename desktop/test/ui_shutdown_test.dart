import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viewfile_desktop/core/viewfile_core.dart';
import 'package:viewfile_desktop/main.dart';

class _Adb extends DesktopAdb {
  final pending = Completer<int>();
  int discoveries = 0;
  var forwarding = false;
  final removed = <int>[];

  /// Leave the forwarding request unanswered, like an adb that hangs.
  var hang = false;

  @override
  Future<List<DesktopDevice>> devices() async {
    discoveries++;
    return [const DesktopDevice('test-serial', 'Test phone', 'device')];
  }

  @override
  Future<void> handOff(DesktopDevice device, String token) async {}

  @override
  Future<int> openPort(DesktopDevice device) {
    forwarding = true;
    return hang ? Completer<int>().future : pending.future;
  }

  @override
  Future<void> closePort(DesktopDevice device, int port) async {
    removed.add(port);
  }
}

/// An adb client that never answers and only ends when it is killed.
class _Client implements Process {
  _Client(this.command);

  final List<String> command;
  final exited = Completer<int>();
  var killed = false;

  @override
  int get pid => 0;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  IOSink get stdin => throw UnsupportedError('no input');
  @override
  Future<int> get exitCode => exited.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!exited.isCompleted) exited.complete(1);
    return true;
  }
}

/// Real command handling over clients that never answer.
class _StuckAdb extends DesktopAdb {
  _StuckAdb() : super(executable: 'adb-stand-in');

  final clients = <_Client>[];

  @override
  Future<Process> startProcess(String executable, List<String> command) async {
    final client = _Client(command);
    clients.add(client);
    return client;
  }
}

class _Store extends DesktopSnapshotStore {
  _Store() : super(directory: '.');

  @override
  Future<List<DesktopSnapshotSummary>> list() async => [];
}

void main() {
  // 设备友好名解析会起一次带超时的 adb 调用，测试里关掉（否则留下待定计时器）。
  ViewFileApp.deviceLabelsDisabled = true;
  testWidgets('window exit awaits a just-opening forward and stops polling', (
    tester,
  ) async {
    final adb = _Adb();
    await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
    await tester.pump();
    expect(adb.forwarding, isTrue);
    final exit = tester.binding.handleRequestAppExit();
    var resolved = false;
    unawaited(exit.then((_) => resolved = true));
    await tester.pump();
    expect(resolved, isFalse);

    adb.pending.complete(9477);
    await tester.pump();
    expect(await exit, AppExitResponse.exit);
    expect(adb.removed, [9477]);

    await tester.pump(const Duration(seconds: 12));
    expect(adb.discoveries, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('window exit stops waiting for an adb that does not answer', (
    tester,
  ) async {
    final adb = _Adb()..hang = true;
    await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
    await tester.pump();
    expect(adb.forwarding, isTrue);
    var resolved = false;
    final exit = tester.binding.handleRequestAppExit().then((response) {
      resolved = true;
      return response;
    });
    await tester.pump();
    // The wait is shown and bounded to two seconds, not adb's twelve.
    expect(resolved, isFalse);
    expect(find.textContaining('正在断开连接…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1900));
    expect(resolved, isFalse);
    await tester.pump(const Duration(milliseconds: 200));
    expect(await exit, AppExitResponse.exit);
    expect(adb.removed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('window exit ends the adb clients it started', (tester) async {
    final adb = _StuckAdb();
    await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
    await tester.pump();
    expect(adb.clients, hasLength(1));
    expect(adb.clients.single.killed, isFalse);

    final exit = tester.binding.handleRequestAppExit();
    var resolved = false;
    unawaited(exit.then((_) => resolved = true));
    await tester.pump();
    // The client never answers, so the wait lasts the full two-second grace.
    expect(resolved, isFalse);
    await tester.pump(const Duration(seconds: 3));
    expect(await exit, AppExitResponse.exit);
    expect(adb.clients.single.killed, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('window exit cuts a download short and waits for its cleanup', (
    tester,
  ) async {
    final scratch = (await tester.runAsync(Directory.systemTemp.createTemp))!;
    addTearDown(() => scratch.deleteSync(recursive: true));
    final adb = _StuckAdb();
    await tester.pumpWidget(ViewFileApp(adb: adb, store: _Store()));
    await tester.pump();
    Future<void>? download;
    await tester.runAsync(() async {
      const phone = DesktopDevice('serial', 'Phone', 'device');
      final pull = adb.pull(
        phone,
        '/storage/emulated/0/Download/holiday.mp4',
        scratch.path,
        directory: false,
      );
      download = expectLater(pull, throwsA(isA<StateError>()));
      while (adb.clients.length < 2) {
        await Future<void>.delayed(Duration.zero);
      }
      // Half of the file has arrived under the temporary name.
      File(adb.clients.last.command.last).writeAsStringSync('half');
    });

    final exit = tester.binding.handleRequestAppExit();
    await tester.pump();
    expect(adb.clients.last.killed, isTrue);
    await tester.runAsync(() => download!);
    await tester.pump();
    expect(await exit, AppExitResponse.exit);
    expect(scratch.listSync(), isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
