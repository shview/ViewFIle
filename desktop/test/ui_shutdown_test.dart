import 'dart:async';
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
    return pending.future;
  }

  @override
  Future<void> closePort(DesktopDevice device, int port) async {
    removed.add(port);
  }
}

class _Store extends DesktopSnapshotStore {
  _Store() : super(directory: '.');

  @override
  Future<List<DesktopSnapshotSummary>> list() async => [];
}

void main() {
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
}
